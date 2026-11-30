//! E-10 differential oracle: the original humantime and one variant on the same inputs.
//! Prints `DIFF <api> <input> | <orig> | <var>` for the first difference and exits 1, or `EQUIVALENT <n>` and 0.
//! Panics count as outputs ("PANIC"); release build with overflow checks so wrap-around shows up as a panic.
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::str::FromStr;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        // xorshift64*, fixed seed: the same inputs for every variant
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n.max(1)
    }
    fn pick<'a, T>(&mut self, v: &'a [T]) -> &'a T {
        &v[self.below(v.len() as u64) as usize]
    }
}

fn run<F: FnOnce() -> String>(f: F) -> String {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| "PANIC".to_string())
}

macro_rules! all_apis {
    ($c:ident, $api:expr, $s:expr, $d:expr, $t:expr) => {
        match $api {
            0 => run(|| format!("{:?}", $c::parse_duration($s).map_err(|e| e.to_string()))),
            1 => run(|| $c::format_duration($d).to_string()),
            2 => run(|| format!("{:?}", $c::parse_rfc3339($s).map_err(|e| e.to_string()))),
            3 => run(|| format!("{:?}", $c::parse_rfc3339_weak($s).map_err(|e| e.to_string()))),
            4 => run(|| $c::format_rfc3339($t).to_string()),
            5 => run(|| $c::format_rfc3339_seconds($t).to_string()),
            6 => run(|| $c::format_rfc3339_millis($t).to_string()),
            7 => run(|| $c::format_rfc3339_micros($t).to_string()),
            8 => run(|| $c::format_rfc3339_nanos($t).to_string()),
            9 => run(|| format!("{:?}", $c::Duration::from_str($s).map(|d| d.to_string()).map_err(|e| e.to_string()))),
            _ => run(|| format!("{:?}", $c::Timestamp::from_str($s).map(|d| d.to_string()).map_err(|e| e.to_string()))),
        }
    };
}

const UNITS: &[&str] = &[
    "nanos", "nsec", "ns", "usec", "us", "µs", "millis", "msec", "ms", "seconds", "second", "secs", "sec", "s",
    "minutes", "minute", "min", "mins", "m", "hours", "hour", "hr", "hrs", "h", "days", "day", "d", "weeks", "week",
    "wk", "wks", "w", "months", "month", "M", "years", "year", "yr", "yrs", "y", "x", "",
];
const NUMS: &[u64] = &[
    0, 1, 2, 9, 10, 11, 23, 24, 25, 29, 30, 31, 59, 60, 61, 99, 100, 101, 365, 366, 999, 1000, 1001, 3599, 3600,
    3601, 86399, 86400, 86401, 604799, 604800, 2629746, 31557600, 999_999_999, 1_000_000_000, u32::MAX as u64,
    u64::MAX / 1000, u64::MAX - 1, u64::MAX,
];
// seconds since the epoch at calendar boundaries: epoch, leap days, 2000-03-01 (the 400-year cycle), year ends,
// and the largest value humantime formats (9999-12-31T23:59:59Z)
const SECS: &[u64] = &[
    0, 1, 59, 60, 86399, 86400, 951_782_399, 951_782_400, 951_868_799, 951_868_800, 951_868_801, 946_684_799,
    946_684_800, 1_078_012_800, 4_107_542_400, 13_574_563_200, 253_402_300_799, 253_402_300_800,
];

fn duration_string(r: &mut Rng) -> String {
    let mut s = String::new();
    for i in 0..1 + r.below(4) {
        if i > 0 && r.below(2) == 0 {
            s.push(' ');
        }
        let n = if r.below(3) == 0 { r.next() % 10_000_000_000 } else { *r.pick(NUMS) };
        s.push_str(&n.to_string());
        if r.below(4) == 0 {
            s.push(' ');
        }
        s.push_str(r.pick(UNITS));
    }
    if r.below(20) == 0 {
        let at: Vec<usize> = s.char_indices().map(|(i, _)| i).chain(std::iter::once(s.len())).collect();
        let i = *r.pick(&at);
        s.insert(i, *r.pick(&['.', '-', ' ', 'a', '9']));
    }
    s
}

fn system_time(r: &mut Rng) -> SystemTime {
    let secs = match r.below(3) {
        0 => *r.pick(SECS) + r.below(3),
        1 => r.next() % 253_402_300_800,
        _ => *r.pick(SECS),
    };
    let any = (r.next() % 1_000_000_000) as u32;
    let nanos = *r.pick(&[0, 1, 999_999_999, 500_000_000, any]);
    UNIX_EPOCH + Duration::new(secs, nanos)
}

fn timestamp_string(r: &mut Rng) -> String {
    let t = system_time(r);
    let mut s = match r.below(4) {
        0 => run(|| orig::format_rfc3339_seconds(t).to_string()),
        1 => run(|| orig::format_rfc3339_millis(t).to_string()),
        2 => run(|| orig::format_rfc3339_nanos(t).to_string()),
        _ => format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
            r.below(10000), r.below(14), r.below(33), r.below(25), r.below(61), r.below(62)
        ),
    };
    match r.below(6) {
        0 => s = s.replacen('T', " ", 1),
        1 => s = s.replace('Z', "+00:00"),
        2 => s = s.replace('Z', ""),
        3 if !s.is_empty() => {
            let i = r.below(s.len() as u64) as usize;
            if s.is_char_boundary(i) && s.is_char_boundary(i + 1) {
                s.replace_range(i..i + 1, &r.below(10).to_string());
            }
        }
        _ => {}
    }
    s
}

fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    let n: u64 = std::env::args().nth(1).and_then(|a| a.parse().ok()).unwrap_or(100_000);
    let mut r = Rng(0x2026_1130_E10E_10E1);
    for i in 0..n {
        let api = i % 11;
        let s = if api == 0 || api == 9 { duration_string(&mut r) } else { timestamp_string(&mut r) };
        let d = Duration::new(if r.below(2) == 0 { *r.pick(NUMS) } else { r.next() }, (r.next() % 1_000_000_000) as u32);
        let t = system_time(&mut r);
        let (a, b) = (all_apis!(orig, api, &s, d, t), all_apis!(var, api, &s, d, t));
        if a != b {
            let input = match api { 1 => format!("{d:?}"), 4..=8 => format!("{t:?}"), _ => format!("{s:?}") };
            println!("DIFF api{api} {input} | {a} | {b}");
            std::process::exit(1);
        }
    }
    println!("EQUIVALENT {n}");
}
