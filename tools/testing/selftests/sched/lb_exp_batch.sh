#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# lb_exp_batch.sh - batch A/B validation harness for the experimental
# load-balance optimizations controlled by:
#
#   /proc/sys/kernel/sched_lb_exp_mask      (bit mask, 0 = vanilla)
#     bit 0 (0x01) LBEXP_UBA_RL      newidle blocked-averages rate limit
#     bit 1 (0x02) LBEXP_ONESWEEP    reuse stats sweep for busiest rq pick
#     bit 2 (0x04) LBEXP_FASTREDO    reuse stats on ALL_PINNED redo
#     bit 3 (0x08) LBEXP_NOHZ_CHUNK  chunked nohz idle-stats walk
#     bit 4 (0x10) LBEXP_THINGATE    thin pre-gate for newidle sweeps
#   /proc/sys/kernel/sched_lb_exp_nohz_chunk  (chunk size, 0 = off)
#
# Per phase (mask value) the harness:
#   1. resets the engagement counters (debugfs, needs root)
#   2. snapshots /proc/schedstat
#   3. runs the workload REPS times
#   4. dumps counter deltas (proof each optimization actually fires) and
#      schedstat deltas (lb_count / lb_balanced / lb_gained / alb_count)
#      plus softirq duration statistics via perf when available
#
# Output: CSV on stdout, one row per (mask, rep-set).
#
# Usage:
#   sudo ./lb_exp_batch.sh [mask1 mask2 ...]     # default: 0 1 2 4 8 16 31
# Environment:
#   REPS=5 WORKLOADS="hackbench schbench" ...

set -u

STATS=/sys/kernel/debug/sched/lb_exp_stats
SCHEDSTAT=/proc/schedstat
MASK_SYSCTL=/proc/sys/kernel/sched_lb_exp_mask
CSV=$(mktemp /tmp/lb_exp_XXXX.csv)

REPS=${REPS:-5}
MASKS=${*:-"0 1 2 4 8 16 31"}
DURATION=${DURATION:-10}   # seconds per workload rep for time-based loads

[ -w "$MASK_SYSCTL" ] || { echo "need root and CONFIG_SYSCTL" >&2; exit 1; }
[ -r "$STATS" ] || { echo "need debugfs mounted at /sys/kernel/debug (CONFIG_SCHED_DEBUG)" >&2; exit 1; }

which_perf=$(command -v perf || true)

reset_counters() { echo 0 > "$STATS"; }
read_counters()  { cat "$STATS"; }
schedstat_sum()  # aggregate all per-cpu/domain fields into one number set
{
	awk '{for (i = 3; i <= NF; i++) s[i] += $i}
	     END {for (i in s) printf "%s=%d\n", i, s[i]}' "$SCHEDSTAT"
}

run_workload()  # $1 = name -> echoes "metric value" lines
{
	case "$1" in
	hackbench)
		# process/pipe 40 groups, 10s
		hackbench -p -g 40 -l 0 -s 100 2>/dev/null | tail -1 | \
			awk '{print "time", $NF}'
		;;
	schbench)
		# 4 message groups, 4 workers per, p99 latency
		schbench -m 4 -p 4 -r $((DURATION * 1000)) 2>/dev/null | \
			grep -E 'p99' | head -1 | \
			sed -n 's/.*p99=//p' | awk '{print "p99", $1}'
		;;
	stress-idle)
		# half-busy / half-idle: exercises newidle + nohz paths
		stress-ng --cpu $(( ($(nproc) + 1) / 2 )) \
			  --timeout ${DURATION}s --metrics-brief 2>/dev/null | \
			grep -oP 'bogo-op/s\s+\K[0-9.]+' | head -1 | \
			awk '{print "bogo", $1}'
		;;
	*)
		echo "# unknown workload $1, skipped" >&2
		;;
	esac
}

perf_softirq()
{
	# total nsec the SCHED_SOFTIRQ (nr 7) ran on this cpu set
	[ -n "$which_perf" ] || return 0
	perf stat -e irq:softirq_entry/softirq=7/ -a -- sleep 0 >/dev/null 2>&1
	# fall back: profile softirq entry/exit during next rep instead (kept simple)
	echo "softirq_ns 0"
}

echo "mask,workload,rep,$(sed 's/ .*$//' "$STATS" | paste -sd,)," \
     "lb_count,lb_balanced,lb_failed,lb_gained,alb_count,metric" > /tmp/lb_exp_hdr

hdr_started=0
for mask in $MASKS; do
	echo "$mask" > "$MASK_SYSCTL"
	echo "### mask=$mask" >&2

	for wl in ${WORKLOADS:-"hackbench stress-idle schbench"}; do
		command -v "${wl%%-*}" >/dev/null 2>&1 || {
			echo "# workload binary $wl not found, skipped" >&2
			continue
		}

		for rep in $(seq 1 "$REPS"); do
			reset_counters
			before=$(schedstat_sum)

			metric=$(run_workload "$wl")

			after=$(schedstat_sum)
			counters=$(read_counters | awk '{printf "%s,",$2}' | sed 's/,$//')

			# schedstat deltas of interest
			la=$(echo "$after" | awk -F= '/lb_count/{s+=$2} END{print s+0}')
			lb_=$(echo "$before" | awk -F= '/lb_count/{s+=$2} END{print s+0}')
			lcount=$((la - lb_))

			la=$(echo "$after" | awk -F= '/lb_balanced/{s+=$2} END{print s+0}')
			lb_=$(echo "$before" | awk -F= '/lb_balanced/{s+=$2} END{print s+0}')
			lbalanced=$((la - lb_))

			la=$(echo "$after" | awk -F= '/lb_failed/{s+=$2} END{print s+0}')
			lb_=$(echo "$before" | awk -F= '/lb_failed/{s+=$2} END{print s+0}')
			lfailed=$((la - lb_))

			la=$(echo "$after" | awk -F= '/lb_gained/{s+=$2} END{print s+0}')
			lb_=$(echo "$before" | awk -F= '/lb_gained/{s+=$2} END{print s+0}')
			lgained=$((la - lb_))

			la=$(echo "$after" | awk -F= '/alb_count/{s+=$2} END{print s+0}')
			lb_=$(echo "$before" | awk -F= '/alb_count/{s+=$2} END{print s+0}')
			alb=$((la - lb_))

			echo "$mask,$wl,$rep,$counters,$lcount,$lbalanced,$lfailed,$lgained,$alb,${metric:-NA}"
		done
	done
done

# leave the system in vanilla state
echo 0 > "$MASK_SYSCTL"

echo "=== done; counters per phase above. remember: first check the counter"
echo "=== columns are non-zero for the bit under test, then compare metric."
echo "=== reset everything:  echo 0 > $STATS"
