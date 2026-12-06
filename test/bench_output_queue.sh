#!/bin/sh
# test/bench_output_queue.sh — B3-4 queue-allocation RED/GREEN discriminator.
#
# The test holds a BView in flight and queues N 4 KiB EdOutput events in the
# editor's Io.queue. With `list.append` (old shape) every enqueue copied the
# whole queue: a 16 MiB per-actor arena is exhausted (exit 134), and with the
# default arena the run takes ~180 s (RED on the 60 s receive timeout). The
# `cons` + single `reverse` shape passes in ~0.04 s. Message order and frame
# bytes are guarded by the golden/replay suites.
#
# A PRECOMPILED image is used deliberately: `tinyactor run <source>` spends
# most of its arena in the COMPILE half, which masks the editor-side signal.
set -u
cd "$(dirname "$0")/.." || exit 1
TA=${TA:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)/tinyactor}
IMG=${TMPDIR:-/tmp}/adme-output-queue.tabc

TA_COMPILE_HEAP=268435456 "$TA" build test/output_queue_alloc_test.ta "$IMG" || exit $?
TA_ACTOR_HEAP=16777216 "$TA" run "$IMG"