import Foundation

// WHAT STANDS AT A SESSION'S INPUT ADDRESS is asked and answered in Rust, in ONE step: `enqueue_vacant`
// (session-send/store.rs) reads both request slots, the writing marker and the shared answer, removes an
// answer nobody can still collect and publishes, all under the directory lock, and wording the refusal
// is `preflight::busy_refusal`. Nothing here reads those files, because a question asked here and
// answered by a write later is what let two senders both be told "queued" (B-5936).

/// How long an answer is somebody's to collect: what its caller said it would wait, and the longest
/// wait anybody makes when it said nothing. The supervisor's tick asks it too (SessionInputTick.swift),
/// so the number it judges an answer by and the one `enqueue_vacant` judges it by cannot disagree.
func sessionInputAnswerLife(_ answer: SessionInputResult) -> TimeInterval {
    sendInputAnswerLife(waitSeconds: answer.waitSeconds.map(Int64.init), defaultWait: sessionInputWaitSeconds)
}
