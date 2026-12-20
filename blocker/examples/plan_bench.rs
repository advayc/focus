//! Offline benchmark. Run with `cargo run --release --example plan_bench`.
//! The fake resolver returns one unique IPv6 address per host, including www.
use focus_block::{new_kill_ips, plan, Blocklist};
use std::{hint::black_box, time::Instant};

fn median_us(count: usize, mut task: impl FnMut()) -> f64 {
    task();
    let mut runs = [0.0; 9];
    for run in &mut runs {
        let start = Instant::now();
        for _ in 0..count {
            task();
        }
        *run = start.elapsed().as_secs_f64() * 1e6 / count as f64;
    }
    runs.sort_by(f64::total_cmp);
    runs[runs.len() / 2]
}

fn main() {
    for (sites, count) in [(10, 300), (100, 30), (1_000, 2), (5_000, 1)] {
        let list = Blocklist {
            entries: (1..=sites).map(|n| format!("{n}.example.test")).collect(),
            ..Blocklist::default()
        };
        let resolve = |host: &str| {
            let index = host
                .trim_start_matches("www.")
                .split('.')
                .next()
                .unwrap()
                .parse::<usize>()
                .unwrap();
            let id = 2 * index + usize::from(host.starts_with("www."));
            vec![format!("2001:db8::{id:x}")]
        };
        let built = plan(&list, &resolve).unwrap();
        assert_eq!(built.domains.len(), sites * 2);
        assert_eq!(built.kill_ips.len(), sites * 2);
        let planning = median_us(count, || {
            black_box(plan(black_box(&list), &resolve).unwrap());
        });
        let mut refreshed = built.kill_ips.clone();
        refreshed[0] = "2001:db8::ffff".into();
        assert_eq!(
            new_kill_ips(&built.kill_ips, &refreshed),
            [refreshed[0].clone()]
        );
        let diff = median_us(count, || {
            black_box(new_kill_ips(black_box(&built.kill_ips), &refreshed));
        });
        println!("{sites} sites, {planning:.2} µs/plan, {diff:.2} µs/IP diff with one change");
    }
}
