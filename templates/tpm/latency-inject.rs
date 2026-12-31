// templates/tpm/latency-inject.rs
//
// StealthVM R4-D4: TPM 응답 지연 주입기 (LD_PRELOAD)
//
// 목적:
//   swtpm 이 unix-socket 으로 쓰는 응답 전에 Infineon SLB9670 류의
//   현실적 지연을 넣는다. 응답 크기 기반 근사:
//     < 20 B              : ~2 ms   (GetCapability, PCR_Read)
//     21-100 B            : ~10 ms  (StartAuthSession, Policy*)
//     101-500 B           : ~80 ms  (Hash, Sign)
//     > 500 B             : ~300 ms (Create, CreatePrimary)
//
// 빌드:
//   rustc --crate-type cdylib latency-inject.rs \
//         -o /opt/stealthvm/lib/libtpm-latency.so
//
// 사용:
//   LD_PRELOAD=/opt/stealthvm/lib/libtpm-latency.so swtpm socket ...

use std::ffi::c_void;
use std::os::raw::{c_int};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

type SizeT = usize;
type SsizeT = isize;
type WriteFn = unsafe extern "C" fn(c_int, *const c_void, SizeT) -> SsizeT;

static REAL_WRITE: Mutex<Option<WriteFn>> = Mutex::new(None);

extern "C" {
    fn dlsym(handle: *mut c_void, symbol: *const u8) -> *mut c_void;
}

fn real_write() -> WriteFn {
    // SV-071: this is reachable from the extern "C" write() below, so a panic
    // here would unwind across the FFI boundary (UB / process abort, crashing
    // swtpm). Recover from a poisoned mutex instead of unwrapping.
    let mut guard = REAL_WRITE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    if guard.is_none() {
        unsafe {
            let p = dlsym(-1isize as *mut c_void, b"write\0".as_ptr());
            if p.is_null() {
                eprintln!("[tpm-latency] dlsym(write) 실패");
                std::process::exit(1);
            }
            *guard = Some(std::mem::transmute::<*mut c_void, WriteFn>(p));
        }
    }
    guard.unwrap()
}

fn sample_gauss(mean_ms: u64, stddev_ms: u64) -> u64 {
    // SV-071: do not panic across the FFI boundary if the clock is before the
    // epoch; fall back to a 0 seed (jitter source only, not correctness).
    let ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let seed = ns as u64;
    let u1 = ((seed.wrapping_mul(2862933555777941757)
                  .wrapping_add(3037000493)) as f64 / u64::MAX as f64).abs().max(1e-10);
    let u2 = ((seed.wrapping_mul(6364136223846793005)
                  .wrapping_add(1442695040888963407)) as f64 / u64::MAX as f64).abs().max(1e-10);
    let z = (-2.0 * u1.ln()).sqrt() * (2.0 * std::f64::consts::PI * u2).cos();
    let v = mean_ms as f64 + stddev_ms as f64 * z;
    v.max(1.0) as u64
}

fn delay_ms_from_size(size: usize) -> u64 {
    match size {
        0..=20       => sample_gauss(2, 1),
        21..=100     => sample_gauss(10, 3),
        101..=500    => sample_gauss(80, 20),
        _            => sample_gauss(300, 80),
    }
}

#[no_mangle]
pub unsafe extern "C" fn write(fd: c_int, buf: *const c_void, count: SizeT) -> SsizeT {
    let orig = real_write();

    // TPM 응답 포맷 감지: tag(2) size(4) rc(4) [payload]
    if count >= 10 && !buf.is_null() {
        let bytes = std::slice::from_raw_parts(buf as *const u8, count);
        let tag = u16::from_be_bytes([bytes[0], bytes[1]]);
        // TPM_ST_NO_SESSIONS=0x8001, TPM_ST_SESSIONS=0x8002
        if tag == 0x8001 || tag == 0x8002 {
            let size = u32::from_be_bytes([bytes[2], bytes[3], bytes[4], bytes[5]]) as usize;
            if size == count {
                let d = delay_ms_from_size(size);
                thread::sleep(Duration::from_millis(d));
                eprintln!("[tpm-latency] response size={} delay={}ms", size, d);
            }
        }
    }

    orig(fd, buf, count)
}
