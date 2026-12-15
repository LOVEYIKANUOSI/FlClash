//! System-wide traffic accounting for the Dawn "流量检查" page.
//!
//! The real work is Windows-only: a LocalSystem ETW consumer subscribing to
//! `Microsoft-Windows-Kernel-Network` (TCP/UDP IPv4/IPv6 send/receive and TCP
//! connection lifecycle events). Per-process attribution is by the PID carried
//! in the event payload, never by the ETW event header's ProcessId.
//!
//! ETW session/event parsing is adapted from XscapeNet
//! (https://github.com/nexouya/XscapeNet, MIT License); this module extends it
//! with connection/session accounting and snapshots for Dawn.
//!
//! Metadata only: no packet payload is decoded or stored. Loopback traffic is
//! skipped because it is local IPC, not computer network usage.

use serde::Serialize;
use std::sync::{Mutex, OnceLock};

#[derive(Clone, Serialize, Default)]
pub struct TrafficSnapshot {
    pub running: bool,
    pub started_at: u64,
    pub updated_at: u64,
    pub processes: Vec<ProcessSnapshot>,
    pub sessions: Vec<SessionSnapshot>,
}

#[derive(Clone, Serialize, Default)]
pub struct ProcessSnapshot {
    pub pid: u32,
    pub name: String,
    pub path: String,
    pub upload: u64,
    pub download: u64,
    pub tcp_sessions: u64,
    pub udp_sessions: u64,
    pub active_sessions: u64,
    pub first_seen: u64,
    pub last_seen: u64,
}

#[derive(Clone, Serialize, Default)]
pub struct SessionSnapshot {
    pub pid: u32,
    pub name: String,
    pub protocol: String,
    pub local_ip: String,
    pub local_port: u16,
    pub domain: String,
    pub remote_ip: String,
    pub remote_port: u16,
    pub upload: u64,
    pub download: u64,
    pub started_at: u64,
    pub last_seen: u64,
    pub active: bool,
}

static COLLECTOR: OnceLock<TrafficCollector> = OnceLock::new();

fn collector() -> &'static TrafficCollector {
    COLLECTOR.get_or_init(TrafficCollector::new)
}

/// Start (or keep running) the system-wide ETW traffic collector.
pub fn start() -> Result<(), String> {
    collector().start()
}

/// Stop the collector; the last snapshot remains available until the next start.
pub fn stop() -> Result<(), String> {
    collector().stop()
}

/// Return the current accounting snapshot.
pub fn snapshot() -> TrafficSnapshot {
    collector().snapshot()
}

#[cfg(not(windows))]
struct TrafficCollector;

#[cfg(not(windows))]
impl TrafficCollector {
    fn new() -> Self {
        Self
    }
    fn start(&self) -> Result<(), String> {
        Err("系统级流量统计仅支持 Windows".into())
    }
    fn stop(&self) -> Result<(), String> {
        Ok(())
    }
    fn snapshot(&self) -> TrafficSnapshot {
        TrafficSnapshot::default()
    }
}

#[cfg(windows)]
mod imp {
    use super::*;
    use std::collections::HashMap;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    use std::ptr;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};
    use windows_sys::core::GUID;
    use windows_sys::Win32::Foundation::{CloseHandle, ERROR_SUCCESS, HANDLE};
    use windows_sys::Win32::System::Diagnostics::Etw::{
        ControlTraceW, EnableTraceEx2, OpenTraceW, ProcessTrace, StartTraceW, CONTROLTRACE_HANDLE,
        EVENT_CONTROL_CODE_ENABLE_PROVIDER,
        EVENT_RECORD, EVENT_TRACE_CONTROL_STOP, EVENT_TRACE_LOGFILEW, EVENT_TRACE_PROPERTIES,
        EVENT_TRACE_REAL_TIME_MODE, PROCESS_TRACE_MODE_EVENT_RECORD, PROCESS_TRACE_MODE_REAL_TIME,
        WNODE_FLAG_TRACED_GUID,
    };
    use windows_sys::Win32::System::Threading::{
        OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    const SESSION_NAME: &str = "FlClashHelperTraffic";
    const KERNEL_NETWORK_GUID: GUID = GUID {
        data1: 0x7dd42a49,
        data2: 0x5329,
        data3: 0x4832,
        data4: [0x8d, 0xfd, 0x43, 0xd9, 0x79, 0x15, 0x3a, 0x88],
    };
    const DNS_CLIENT_GUID: GUID = GUID {
        data1: 0x1c95126e,
        data2: 0x7eea,
        data3: 0x49a9,
        data4: [0xa3, 0xfe, 0xa3, 0x78, 0xb0, 0x3d, 0xdb, 0x4d],
    };
    const SESSION_IDLE_SECS: u64 = 120;
    const SESSION_ACTIVE_SECS: u64 = 300;
    const MAX_SESSIONS: usize = 4096;

    #[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
    enum Ip {
        V4(u32),
        V6(u128),
    }

    impl Ip {
        fn is_loopback(self) -> bool {
            match self {
                Ip::V4(v) => Ipv4Addr::from(v).is_loopback(),
                Ip::V6(v) => Ipv6Addr::from(v).is_loopback(),
            }
        }
        fn display(self) -> String {
            match self {
                Ip::V4(v) => Ipv4Addr::from(v).to_string(),
                Ip::V6(v) => Ipv6Addr::from(v).to_string(),
            }
        }
    }

    #[derive(Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
    struct Endpoint {
        ip: Ip,
        port: u16,
    }

    impl Endpoint {
        fn ip(self) -> Ip {
            self.ip
        }
        fn display_ip(self) -> String {
            self.ip.display()
        }
    }

    #[derive(Clone, Copy, PartialEq, Eq, Hash)]
    struct SessionKey {
        pid: u32,
        udp: bool,
        a: Endpoint,
        b: Endpoint,
    }

    #[derive(Clone)]
    struct ProcessTotals {
        pid: u32,
        name: String,
        path: String,
        upload: u64,
        download: u64,
        tcp_sessions: u64,
        udp_sessions: u64,
        first_seen: u64,
        last_seen: u64,
    }

    #[derive(Clone)]
    struct SessionTotals {
        pid: u32,
        udp: bool,
        local: Endpoint,
        remote: Endpoint,
        upload: u64,
        download: u64,
        started_at: u64,
        last_seen: u64,
        closed: bool,
    }

    #[derive(Default)]
    struct TrafficData {
        processes: HashMap<u32, ProcessTotals>,
        sessions: HashMap<SessionKey, SessionTotals>,
    }

    struct Prefix {
        pid: u32,
        size: u32,
        daddr: Ip,
        saddr: Ip,
        dport: u16,
        sport: u16,
    }

    fn parse_prefix(data: &[u8], is_v6: bool) -> Option<Prefix> {
        if is_v6 {
            if data.len() < 44 {
                return None;
            }
            let pid = u32::from_le_bytes(data[0..4].try_into().ok()?);
            let size = u32::from_le_bytes(data[4..8].try_into().ok()?);
            let daddr = Ip::V6(u128::from_be_bytes(data[8..24].try_into().ok()?));
            let saddr = Ip::V6(u128::from_be_bytes(data[24..40].try_into().ok()?));
            let dport = u16::from_be_bytes(data[40..42].try_into().ok()?);
            let sport = u16::from_be_bytes(data[42..44].try_into().ok()?);
            Some(Prefix {
                pid,
                size,
                daddr,
                saddr,
                dport,
                sport,
            })
        } else {
            if data.len() < 20 {
                return None;
            }
            let pid = u32::from_le_bytes(data[0..4].try_into().ok()?);
            let size = u32::from_le_bytes(data[4..8].try_into().ok()?);
            let daddr = Ip::V4(u32::from_be_bytes(data[8..12].try_into().ok()?));
            let saddr = Ip::V4(u32::from_be_bytes(data[12..16].try_into().ok()?));
            let dport = u16::from_be_bytes(data[16..18].try_into().ok()?);
            let sport = u16::from_be_bytes(data[18..20].try_into().ok()?);
            Some(Prefix {
                pid,
                size,
                daddr,
                saddr,
                dport,
                sport,
            })
        }
    }

    fn endpoint(ip: Ip, port: u16) -> Endpoint {
        Endpoint { ip, port }
    }

    fn canonical(a: Endpoint, b: Endpoint) -> (Endpoint, Endpoint) {
        if a <= b {
            (a, b)
        } else {
            (b, a)
        }
    }

    fn now_unix() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_secs())
            .unwrap_or(0)
    }

    /// ETW EVENT_HEADER.TimeStamp is 100ns ticks since 1601-01-01.
    fn event_unix(ts: i64) -> u64 {
        if ts <= 0 {
            return now_unix();
        }
        (ts as u64 / 10_000_000).saturating_sub(11_644_473_600)
    }

    fn resolve_process(pid: u32) -> (String, String) {
        if pid == 0 {
            return ("System Idle".into(), String::new());
        }
        if pid == 4 {
            return ("System".into(), "ntoskrnl.exe".into());
        }
        unsafe {
            let handle: HANDLE = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if handle == 0 {
                return (format!("pid-{pid}"), String::new());
            }
            let mut buf = vec![0u16; 1024];
            let mut len = buf.len() as u32;
            let ok = QueryFullProcessImageNameW(handle, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut len) != 0;
            CloseHandle(handle);
            if !ok || len == 0 {
                return (format!("pid-{pid}"), String::new());
            }
            let path = String::from_utf16_lossy(&buf[..len as usize]);
            let name = path
                .rsplit('\\')
                .next()
                .filter(|name| !name.is_empty())
                .unwrap_or("unknown")
                .to_string();
            (name, path)
        }
    }

    struct State {
        data: TrafficData,
        process_names: HashMap<u32, (String, String)>,
        dns_cache: HashMap<String, String>,
        started_at: u64,
        updated_at: u64,
        running: bool,
        // The key that lets an explicit stop wake ProcessTrace.
        explicit_stop: bool,
    }

    pub(super) struct TrafficCollector {
        state: Mutex<State>,
        etw_running: AtomicBool,
        trace_done: Mutex<bool>,
    }

    impl TrafficCollector {
        pub(super) fn new() -> Self {
            Self {
                state: Mutex::new(State {
                    data: TrafficData::default(),
                    process_names: HashMap::new(),
                    dns_cache: HashMap::new(),
                    started_at: 0,
                    updated_at: 0,
                    running: false,
                    explicit_stop: false,
                }),
                etw_running: AtomicBool::new(false),
                trace_done: Mutex::new(false),
            }
        }

        pub(super) fn start(&self) -> Result<(), String> {
            let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
            if state.running {
                return Ok(());
            }
            stop_stale_session();
            let name = to_wide(SESSION_NAME);
            let props = trace_properties(&name);
            let mut session_handle = CONTROLTRACE_HANDLE { Value: 0 };
            let status = unsafe {
                StartTraceW(
                    &mut session_handle,
                    name.as_ptr(),
                    props.as_ptr() as *mut EVENT_TRACE_PROPERTIES,
                )
            };
            if status != ERROR_SUCCESS {
                return Err(format!("StartTraceW failed: {status}"));
            }
            let status = unsafe {
                EnableTraceEx2(
                    session_handle,
                    &KERNEL_NETWORK_GUID,
                    EVENT_CONTROL_CODE_ENABLE_PROVIDER,
                    4,
                    0xFFFF_FFFF_FFFF_FFFF,
                    0,
                    0,
                    ptr::null(),
                )
            };
            if status != ERROR_SUCCESS {
                stop_session_by_name(&name);
                return Err(format!("EnableTraceEx2 failed: {status}"));
            }
            // Best-effort: DNS-Client gives IP -> domain hints for session display.
            unsafe {
                let _ = EnableTraceEx2(
                    session_handle,
                    &DNS_CLIENT_GUID,
                    EVENT_CONTROL_CODE_ENABLE_PROVIDER,
                    4,
                    0xFFFF_FFFF_FFFF_FFFF,
                    0,
                    0,
                    ptr::null(),
                );
            }
            state.data = TrafficData::default();
            state.process_names.clear();
            state.dns_cache.clear();
            state.started_at = now_unix();
            state.updated_at = state.started_at;
            state.running = true;
            state.explicit_stop = false;
            self.etw_running.store(true, Ordering::SeqCst);
            *self.trace_done.lock().unwrap_or_else(|error| error.into_inner()) = false;

            let name_for_thread = name.clone();
            let running = &self.etw_running as *const AtomicBool as usize;
            let result = std::thread::Builder::new()
                .name("flclash-etw-traffic".into())
                .spawn(move || {
                    let mut logfile: EVENT_TRACE_LOGFILEW = unsafe { std::mem::zeroed() };
                    logfile.LoggerName = name_for_thread.as_ptr() as *mut u16;
                    logfile.Anonymous1.ProcessTraceMode =
                        PROCESS_TRACE_MODE_REAL_TIME | PROCESS_TRACE_MODE_EVENT_RECORD;
                    logfile.Anonymous2.EventRecordCallback = Some(event_callback);
                    let trace_handle = unsafe { OpenTraceW(&mut logfile) };
                    if trace_handle.Value == 0 || trace_handle.Value == u64::MAX {
                        // SAFETY: the pointer is only compared, never dereferenced.
                        unsafe { &*(running as *const AtomicBool) }.store(false, Ordering::SeqCst);
                        return;
                    }
                    let handles = [trace_handle];
                    let _ = unsafe { ProcessTrace(handles.as_ptr(), 1, ptr::null(), ptr::null()) };
                    unsafe { &*(running as *const AtomicBool) }.store(false, Ordering::SeqCst);
                });
            if let Err(error) = result {
                stop_session_by_name(&name);
                self.etw_running.store(false, Ordering::SeqCst);
                state.running = false;
                return Err(format!("spawn ETW consumer failed: {error}"));
            }
            Ok(())
        }

        pub(super) fn stop(&self) -> Result<(), String> {
            let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
            if !state.running {
                return Ok(());
            }
            state.explicit_stop = true;
            let name = to_wide(SESSION_NAME);
            stop_session_by_name(&name);
            state.running = false;
            Ok(())
        }

        pub(super) fn snapshot(&self) -> TrafficSnapshot {
            let mut state = self.state.lock().unwrap_or_else(|error| error.into_inner());
            let running = state.running && self.etw_running.load(Ordering::SeqCst);
            if state.running && !running {
                state.running = false;
            }
            let now = now_unix();
            state.updated_at = now;
            // expire stale UDP/closed sessions in a bounded map
            if state.data.sessions.len() > MAX_SESSIONS {
                let keys: Vec<SessionKey> = state
                    .data
                    .sessions
                    .iter()
                    .filter(|(_, session)| {
                        now.saturating_sub(session.last_seen) > SESSION_IDLE_SECS
                            || (session.closed
                                && now.saturating_sub(session.last_seen) > SESSION_IDLE_SECS)
                    })
                    .map(|(key, _)| *key)
                    .collect();
                for key in keys {
                    state.data.sessions.remove(&key);
                }
            }
            let active_by_pid: HashMap<u32, u64> = state
                .data
                .sessions
                .values()
                .filter(|session| {
                    !session.closed && now.saturating_sub(session.last_seen) <= SESSION_ACTIVE_SECS
                })
                .fold(HashMap::new(), |mut acc, session| {
                    *acc.entry(session.pid).or_insert(0) += 1;
                    acc
                });
            let mut processes: Vec<ProcessSnapshot> = state
                .data
                .processes
                .values()
                .map(|process| ProcessSnapshot {
                    pid: process.pid,
                    name: process.name.clone(),
                    path: process.path.clone(),
                    upload: process.upload,
                    download: process.download,
                    tcp_sessions: process.tcp_sessions,
                    udp_sessions: process.udp_sessions,
                    active_sessions: active_by_pid.get(&process.pid).copied().unwrap_or(0),
                    first_seen: process.first_seen,
                    last_seen: process.last_seen,
                })
                .collect();
            processes.sort_by(|left, right| {
                (right.upload + right.download).cmp(&(left.upload + left.download))
            });
            let mut sessions: Vec<SessionSnapshot> = state
                .data
                .sessions
                .values()
                .map(|session| {
                    let (name, _) = state
                        .process_names
                        .get(&session.pid)
                        .cloned()
                        .unwrap_or_else(|| (format!("pid-{}", session.pid), String::new()));
                    SessionSnapshot {
                        pid: session.pid,
                        name,
                        protocol: if session.udp { "udp" } else { "tcp" }.into(),
                        local_ip: session.local.display_ip(),
                        local_port: session.local.port,
                        domain: state
                            .dns_cache
                            .get(&session.remote.display_ip())
                            .cloned()
                            .unwrap_or_default(),
                        remote_ip: session.remote.display_ip(),
                        remote_port: session.remote.port,
                        upload: session.upload,
                        download: session.download,
                        started_at: session.started_at,
                        last_seen: session.last_seen,
                        active: !session.closed
                            && now.saturating_sub(session.last_seen) <= SESSION_ACTIVE_SECS,
                    }
                })
                .collect();
            sessions.sort_by(|left, right| {
                (right.upload + right.download).cmp(&(left.upload + left.download))
            });
            sessions.truncate(500);
            TrafficSnapshot {
                running,
                started_at: state.started_at,
                updated_at: now,
                processes,
                sessions,
            }
        }
    }

    fn to_wide(value: &str) -> Vec<u16> {
        value.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn trace_properties(name: &[u16]) -> Vec<u64> {
        let size = std::mem::size_of::<EVENT_TRACE_PROPERTIES>() + name.len() * 2 + 16;
        let words = size.div_ceil(8);
        let mut buffer = vec![0u64; words];
        unsafe {
            let properties = buffer.as_mut_ptr() as *mut EVENT_TRACE_PROPERTIES;
            (*properties).Wnode.BufferSize = (words * 8) as u32;
            (*properties).Wnode.Flags = WNODE_FLAG_TRACED_GUID;
            (*properties).Wnode.ClientContext = 1;
            (*properties).LogFileMode = EVENT_TRACE_REAL_TIME_MODE;
            (*properties).LoggerNameOffset = std::mem::size_of::<EVENT_TRACE_PROPERTIES>() as u32;
            let target = (buffer.as_mut_ptr() as *mut u8)
                .add(std::mem::size_of::<EVENT_TRACE_PROPERTIES>()) as *mut u16;
            ptr::copy_nonoverlapping(name.as_ptr(), target, name.len());
        }
        buffer
    }

    fn stop_session_by_name(name: &[u16]) {
        let mut props = trace_properties(name);
        unsafe {
            let _ = ControlTraceW(
                CONTROLTRACE_HANDLE { Value: 0 },
                name.as_ptr(),
                props.as_mut_ptr() as *mut EVENT_TRACE_PROPERTIES,
                EVENT_TRACE_CONTROL_STOP,
            );
        }
    }

    fn stop_stale_session() {
        let name = to_wide(SESSION_NAME);
        stop_session_by_name(&name);
    }

    fn guid_eq(left: &GUID, right: &GUID) -> bool {
        left.data1 == right.data1
            && left.data2 == right.data2
            && left.data3 == right.data3
            && left.data4 == right.data4
    }

    /// Extracts the UTF-16LE QueryName and resolved IPs from DNS-Client 3008/3020.
    fn parse_dns_client_payload(data: &[u8]) -> Option<(String, Vec<String>)> {
        if data.len() < 8 {
            return None;
        }
        let u16s: Vec<u16> = data
            .chunks_exact(2)
            .map(|chunk| u16::from_le_bytes([chunk[0], chunk[1]]))
            .collect();
        let null_pos = u16s.iter().position(|&c| c == 0)?;
        let domain = String::from_utf16_lossy(&u16s[..null_pos])
            .trim_end_matches('.')
            .to_lowercase();
        if domain.is_empty() || !domain.contains('.') {
            return None;
        }
        let rest = String::from_utf16_lossy(&u16s[null_pos + 1..]);
        let mut ips = Vec::new();
        for token in rest.split(|c: char| c == ';' || c == '\0' || c.is_whitespace()) {
            let cleaned = token.trim_start_matches("type: 5 ").trim();
            if let Ok(ip) = cleaned.parse::<IpAddr>() {
                ips.push(ip.to_string());
            }
        }
        if ips.is_empty() {
            None
        } else {
            Some((domain, ips))
        }
    }

    unsafe extern "system" fn event_callback(record: *mut EVENT_RECORD) {
        if record.is_null() {
            return;
        }
        let rec = &*record;
        let provider = &rec.EventHeader.ProviderId;
        let is_network = guid_eq(provider, &KERNEL_NETWORK_GUID);
        let is_dns = guid_eq(provider, &DNS_CLIENT_GUID);
        if !is_network && !is_dns {
            return;
        }
        let id = rec.EventHeader.EventDescriptor.Id;
        if rec.UserData.is_null() || rec.UserDataLength == 0 {
            return;
        }
        let data = std::slice::from_raw_parts(rec.UserData as *const u8, rec.UserDataLength as usize);
        if is_dns {
            if id == 3008 || id == 3020 {
                if let Some((domain, ips)) = parse_dns_client_payload(data) {
                    let collector = collector();
                    let mut state = collector
                        .state
                        .lock()
                        .unwrap_or_else(|error| error.into_inner());
                    if state.dns_cache.len() > 8192 {
                        state.dns_cache.clear();
                    }
                    for ip in ips {
                        state.dns_cache.insert(ip, domain.clone());
                    }
                }
            }
            return;
        }
        let ts = event_unix(rec.EventHeader.TimeStamp);
        let is_v6 = matches!(
            id,
            26 | 27 | 28 | 29 | 30 | 31 | 32 | 33 | 34 | 58 | 59
        );
        let is_bytes = matches!(id, 10 | 11 | 26 | 27 | 42 | 43 | 58 | 59);
        let is_tcp_session = matches!(id, 15 | 31);
        let is_tcp_close = matches!(id, 13 | 29);
        if !is_bytes && !is_tcp_session && !is_tcp_close {
            return;
        }
        if is_tcp_session {
            // Lifecycle events carry the owner PID as their first field; their
            // payload is shorter than the byte-count events.
            if data.len() < 4 {
                return;
            }
            let pid = u32::from_le_bytes([data[0], data[1], data[2], data[3]]);
            if pid == 0 {
                return;
            }
            let collector = collector();
            let mut state = collector
                .state
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            let process_name = state
                .process_names
                .entry(pid)
                .or_insert_with(|| resolve_process(pid))
                .clone();
            let process = state
                .data
                .processes
                .entry(pid)
                .or_insert_with(|| ProcessTotals {
                    pid,
                    name: process_name.0,
                    path: process_name.1,
                    upload: 0,
                    download: 0,
                    tcp_sessions: 0,
                    udp_sessions: 0,
                    first_seen: ts,
                    last_seen: ts,
                });
            process.last_seen = ts;
            process.tcp_sessions = process.tcp_sessions.saturating_add(1);
            return;
        }
        let Some(prefix) = parse_prefix(data, is_v6) else {
            return;
        };
        let pid = prefix.pid;
        if pid == 0 {
            return;
        }
        let collector = collector();
        let mut state = collector
            .state
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let process_name = state
            .process_names
            .entry(pid)
            .or_insert_with(|| resolve_process(pid))
            .clone();
        let saddr = endpoint(prefix.saddr, prefix.sport);
        let daddr = endpoint(prefix.daddr, prefix.dport);
        if saddr.ip().is_loopback() || daddr.ip().is_loopback() {
            return;
        }
        if is_tcp_close {
            let (first, second) = canonical(saddr, daddr);
            let key = SessionKey {
                pid,
                udp: false,
                a: first,
                b: second,
            };
            if let Some(session) = state.data.sessions.get_mut(&key) {
                session.closed = true;
                session.last_seen = ts;
            }
            return;
        }
        let udp = matches!(id, 42 | 43 | 58 | 59);
        let send = matches!(id, 10 | 26 | 42 | 58);
        let size = prefix.size as u64;
        if size == 0 {
            return;
        }
        // send: local = source; receive: local = destination (the socket's owner).
        let (local, remote) = if send {
            (saddr, daddr)
        } else {
            (daddr, saddr)
        };
        let (first, second) = canonical(local, remote);
        let key = SessionKey {
            pid,
            udp,
            a: first,
            b: second,
        };
        let is_new = match state.data.sessions.get(&key) {
            Some(session) => {
                if udp && ts.saturating_sub(session.last_seen) > SESSION_IDLE_SECS {
                    true
                } else {
                    false
                }
            }
            None => true,
        };
        {
            let session = if is_new {
                state.data.sessions.insert(
                    key,
                    SessionTotals {
                        pid,
                        udp,
                        local,
                        remote,
                        upload: 0,
                        download: 0,
                        started_at: ts,
                        last_seen: ts,
                        closed: false,
                    },
                );
                state.data.sessions.get_mut(&key).unwrap()
            } else {
                state.data.sessions.get_mut(&key).unwrap()
            };
            session.last_seen = ts;
            session.closed = false;
            if send {
                session.upload = session.upload.saturating_add(size);
            } else {
                session.download = session.download.saturating_add(size);
            }
        }
        let process = state
            .data
            .processes
            .entry(pid)
            .or_insert_with(|| ProcessTotals {
                pid,
                name: process_name.0.clone(),
                path: process_name.1.clone(),
                upload: 0,
                download: 0,
                tcp_sessions: 0,
                udp_sessions: 0,
                first_seen: ts,
                last_seen: ts,
            });
        process.last_seen = ts;
        if is_new && udp {
            process.udp_sessions = process.udp_sessions.saturating_add(1);
        }
        if send {
            process.upload = process.upload.saturating_add(size);
        } else {
            process.download = process.download.saturating_add(size);
        }
    }
}

#[cfg(windows)]
use imp::TrafficCollector;
