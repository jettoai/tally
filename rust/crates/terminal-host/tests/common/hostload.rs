//! What the host was doing while a controlled run ran: a sampler (every 5 seconds) of the 1-minute load and the
//! CPU idle share, and the representativeness rule of the performance acceptance. The run is meant for a
//! busy machine (the daily-use one), so the rule asks for load, not calm: a sample is busy when
//! load1m / cores >= 1 or idle <= 30%; a run is representative when at least half of the valid samples
//! before it (60 s) and during it are busy and each window is covered by at least 90% of the samples it
//! should have. A failed reading is not a sample (never a zero load); extreme samples are never dropped.
#![allow(dead_code)]
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const EVERY: Duration = Duration::from_secs(5);

pub fn sh(cmd: &str, args: &[&str]) -> String {
    Command::new(cmd).args(args).output().map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()).unwrap_or_default()
}

/// Runs a command for at most `secs` seconds. One that is still running then (a `top` stuck in the kernel
/// stayed so for over 20 minutes on this host) is killed and abandoned and the reading is missing, never zero.
pub fn bounded(cmd: &str, args: &[&str], secs: u64) -> Option<String> {
    let mut child = Command::new(cmd).args(args).stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::null()).spawn().ok()?;
    let until = Instant::now() + Duration::from_secs(secs);
    loop {
        match child.try_wait().ok()? {
            Some(st) if st.success() => break,
            Some(_) => return None,
            None if Instant::now() >= until => {
                let _ = child.kill();
                return None;
            }
            None => std::thread::sleep(Duration::from_millis(50)),
        }
    }
    let mut out = String::new();
    std::io::Read::read_to_string(child.stdout.as_mut()?, &mut out).ok()?;
    Some(out)
}

/// The CPU idle share (%) of the last line of `iostat -c 2 -w 1`, counted from the end because the disk
/// columns before it differ from machine to machine (`... us sy id 1m 5m 15m`).
pub fn idle_from_iostat(text: &str) -> Option<f64> {
    let f: Vec<&str> = text.lines().rev().find(|l| !l.trim().is_empty())?.split_whitespace().collect();
    f.len().checked_sub(4).and_then(|i| f[i].parse().ok())
}

fn cpu_idle_percent() -> Option<f64> {
    idle_from_iostat(&bounded("iostat", &["-c", "2", "-w", "1"], 6)?)
}

fn load_1m() -> Option<f64> {
    let mut l = [0f64; 3];
    // SAFETY: getloadavg fills at most 3 doubles; it returns how many it filled, -1 on failure.
    (unsafe { libc::getloadavg(l.as_mut_ptr(), 3) } >= 1).then_some(l[0])
}

pub fn cores() -> f64 {
    std::thread::available_parallelism().map_or(1, |n| n.get()) as f64
}

pub fn host_facts(dir: &std::path::Path) {
    let exe = std::env::current_exe().unwrap();
    println!("HOST uname: {}", sh("uname", &["-a"]));
    println!("HOST os: {}", sh("sw_vers", &["-productVersion"]));
    println!("HOST cpu: {} cores={} mem={}", sh("sysctl", &["-n", "machdep.cpu.brand_string"]), sh("sysctl", &["-n", "hw.ncpu"]), sh("sysctl", &["-n", "hw.memsize"]));
    println!("HOST fs: {}", sh("sh", &["-c", &format!("df {} | tail -1; mount | grep ' / '", dir.display())]));
    println!("HOST load: {}", sh("uptime", &[]));
    println!("HOST binary: {} {}", exe.display(), sh("shasum", &["-a", "256", &exe.display().to_string()]));
    println!("HOST profile: {}", if cfg!(debug_assertions) { "debug" } else { "release" });
}

#[derive(Clone, Copy)]
pub struct Sample {
    pub at: Instant,
    pub load: f64,
    pub idle: f64,
}

impl Sample {
    pub fn busy(&self) -> bool {
        self.load / cores() >= 1.0 || self.idle <= 30.0
    }
}

/// One reading; one that fails is printed and not recorded (never a zero load).
fn take(samples: &Mutex<Vec<Sample>>) {
    let (idle, load) = (cpu_idle_percent(), load_1m());
    match (idle, load) {
        (Some(idle), Some(load)) => samples.lock().unwrap().push(Sample { at: Instant::now(), load, idle }),
        _ => println!("LOAD sample failed (idle={idle:?} load={load:?}): not counted"),
    }
}

pub struct Sampler {
    samples: Arc<Mutex<Vec<Sample>>>,
    stop: Arc<AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Sampler {
    /// Starts sampling now; a reading that fails is printed and not recorded.
    pub fn start() -> Sampler {
        let (samples, stop) = (Arc::new(Mutex::new(vec![])), Arc::new(AtomicBool::new(false)));
        let (s2, stop2) = (samples.clone(), stop.clone());
        let thread = std::thread::spawn(move || {
            let mut tick = Instant::now();
            while !stop2.load(Ordering::Relaxed) {
                take(&s2);
                tick += EVERY;
                while Instant::now() < tick && !stop2.load(Ordering::Relaxed) {
                    std::thread::sleep(Duration::from_millis(200));
                }
            }
        });
        Sampler { samples, stop, thread: Some(thread) }
    }

    /// One more reading right now, on top of the ticks: a round that lasts 15 seconds would otherwise get
    /// two or three of them by luck of the phase. A real reading like any other, counted like any other.
    pub fn sample_now(&self) {
        take(&self.samples);
    }

    /// The samples taken in `[from, to]` summarized; printed as one `LOAD` line.
    pub fn window(&self, label: &str, from: Instant, to: Instant) -> Window {
        let mine: Vec<Sample> = self.samples.lock().unwrap().iter().filter(|s| s.at >= from && s.at <= to).copied().collect();
        let expected = (to.saturating_duration_since(from).as_secs_f64() / EVERY.as_secs_f64()).floor() as usize;
        let mut loads: Vec<f64> = mine.iter().map(|s| s.load).collect();
        loads.sort_by(f64::total_cmp);
        let n = mine.len().max(1) as f64;
        let w = Window {
            valid: mine.len(),
            expected,
            busy: mine.iter().filter(|s| s.busy()).count() as f64 / n,
            median_load: loads.get(loads.len() / 2).copied().unwrap_or(f64::NAN),
            max_load: loads.last().copied().unwrap_or(f64::NAN),
            extreme: mine.iter().filter(|s| s.load > 8.0 * cores()).count() as f64 / n,
            min_idle: mine.iter().map(|s| s.idle).fold(f64::NAN, f64::min),
        };
        println!(
            "LOAD {label}: valid={}/{} coverage={:.0}% busy={:.0}% load1m median={:.1} max={:.1} (cores={}) over_8x_cores={:.0}% min_idle={:.1}%",
            w.valid,
            w.expected,
            w.coverage() * 100.0,
            w.busy * 100.0,
            w.median_load,
            w.max_load,
            cores(),
            w.extreme * 100.0,
            w.min_idle
        );
        w
    }

    pub fn finish(mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

pub struct Window {
    pub valid: usize,
    pub expected: usize,
    pub busy: f64,
    pub median_load: f64,
    pub max_load: f64,
    pub extreme: f64,
    pub min_idle: f64,
}

impl Window {
    pub fn coverage(&self) -> f64 {
        if self.expected == 0 {
            return 1.0;
        }
        self.valid as f64 / self.expected as f64
    }

    /// Why this window does not count as representative of a busy host (empty: it does).
    pub fn unrepresentative(&self, what: &str, need_busy_half: bool) -> Vec<String> {
        let mut why = vec![];
        if self.coverage() < 0.9 {
            why.push(format!("{what}: only {} of {} samples were taken (< 90%)", self.valid, self.expected));
        }
        // Written as a negation on purpose: a NaN share (no samples) is "not busy", never representative.
        #[allow(clippy::neg_cmp_op_on_partial_ord)]
        if need_busy_half && !(self.busy >= 0.5) {
            why.push(format!("{what}: {:.0}% of the samples were busy (< 50%): the host was not busy", self.busy * 100.0));
        }
        why
    }
}

/// The 60 seconds of sampling before a run: waits them out and returns the window.
pub fn before_the_run(sampler: &Sampler) -> Window {
    let from = Instant::now();
    std::thread::sleep(Duration::from_secs(60));
    sampler.window("before the run (60 s)", from, Instant::now())
}
