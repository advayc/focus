//! Bound both the number of simultaneous system lookups and the time spent
//! waiting. There are no persistent threads or timers between refreshes.
use focus_block::{plan_with_dns, Blocklist, Plan};
use std::collections::HashMap;
use std::net::ToSocketAddrs;
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const WORKERS: usize = 4;
const STALL: Duration = Duration::from_secs(3);
const BUDGET: Duration = Duration::from_secs(15);

pub fn build(list: &Blocklist, previous: Option<&Plan>) -> Result<Plan, String> {
    plan_with_dns(list, previous, |names| {
        resolve(names, STALL, BUDGET, |host| {
            (host, 0u16)
                .to_socket_addrs()
                .map(|results| results.map(|a| a.ip().to_string()).collect())
                .unwrap_or_default()
        })
    })
}

fn resolve(
    names: Vec<String>,
    stall: Duration,
    budget: Duration,
    lookup: impl Fn(&str) -> Vec<String> + Clone + Send + 'static,
) -> HashMap<String, Vec<String>> {
    let deadline = Instant::now() + budget;
    let count = names.len();
    let jobs = Arc::new(Mutex::new(names.into_iter()));
    let (tx, rx) = mpsc::channel();
    for _ in 0..WORKERS.min(count) {
        let (jobs, tx, lookup) = (Arc::clone(&jobs), tx.clone(), lookup.clone());
        let _ = thread::Builder::new().spawn(move || loop {
            let next = jobs.lock().unwrap().next();
            let Some(host) = next else { break };
            let addresses = lookup(&host);
            if tx.send((host, addresses)).is_err() {
                break;
            }
        });
    }
    drop(tx);
    let mut answers = HashMap::with_capacity(count);
    while answers.len() < count {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break;
        }
        let Ok((name, ips)) = rx.recv_timeout(stall.min(left)) else {
            break;
        };
        answers.insert(name, ips);
    }
    answers
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn many_names_use_a_bounded_number_of_threads() {
        let names: Vec<_> = (0..500).map(|i| format!("{i}.test")).collect();
        let threads = Arc::new(Mutex::new(std::collections::HashSet::new()));
        let workers = Arc::clone(&threads);
        let answers = resolve(names.clone(), STALL, BUDGET, move |host| {
            workers.lock().unwrap().insert(thread::current().id());
            vec![host.to_owned()]
        });
        assert_eq!(answers.len(), names.len());
        for name in names {
            assert_eq!(answers[&name], [name]);
        }
        assert!(threads.lock().unwrap().len() <= WORKERS);
    }

    #[test]
    fn a_stalled_worker_does_not_hold_up_a_session() {
        let (unblock, wait) = mpsc::channel::<()>();
        let wait = Arc::new(Mutex::new(wait));
        let start = Instant::now();
        let answers = resolve(
            vec!["slow.test".into()],
            Duration::from_millis(20),
            BUDGET,
            move |_| {
                let _ = wait.lock().unwrap().recv_timeout(Duration::from_secs(5));
                vec![]
            },
        );
        let _ = unblock.send(());
        assert!(answers.is_empty());
        assert!(start.elapsed() < Duration::from_secs(2));
    }
}
