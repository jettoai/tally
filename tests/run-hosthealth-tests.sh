#!/bin/bash
# Compiles the host-health watch's pure halves (Tally/Core/HostHealthLogic.swift, the state machine
# and the report both targets read, HostHealthNaming.swift, who an alarm that is still on names next,
# and TallyCLI/HostHealthKnockLogic.swift, what the supervisor's station decides) together with an
# assertion harness, and runs it. KeystrokeText.swift comes with them: the sentence a session is
# told repairs the process names in it through that one rule. All of them depend only on Foundation,
# so no Xcode target is needed; exits non-zero on failure.
#
# The harness is three files, the division tests/supervisor keeps: main.swift holds the fixtures,
# `expect` and the tally, knockchecks.swift holds the knock's own half (split on size, 2026-09-05)
# and namingchecks.swift the alarm that is still on and the one a restart resumes (B-2238).
#
# The suite also reads this feature's sources as text at the end. Those assertions are the
# structural promises this feature was accepted under - no timer of its own, no subprocess, two
# syscalls on the ordinary sample, the process-table walk confined to the branch that has just
# raised an alarm (measured between that branch's own braces, not from where it opens), and the
# station speaking last through the knock's existing door - and not one of them can be driven from a
# harness: they need a running timer, a live session and a machine actually in trouble.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d)/run
swiftc -o "$out" tests/hosthealth/main.swift tests/hosthealth/knockchecks.swift tests/hosthealth/namingchecks.swift \
  tests/hosthealth/cpuchecks.swift tests/hosthealth/queuechecks.swift tests/hosthealth/loadgatechecks.swift \
  Tally/Core/HostHealthLogic.swift Tally/Core/HostHealthCPU.swift Tally/Core/HostQueue.swift Tally/Core/HostHealthStatus.swift Tally/Core/HostHealthNaming.swift Tally/Core/HostHealthSessions.swift \
  Tally/Core/KeystrokeText.swift TallyCLI/HostHealthKnockLogic.swift \
  Tally/Core/HostLoadGate.swift Tally/Core/HostAlertCommand.swift
"$out"
