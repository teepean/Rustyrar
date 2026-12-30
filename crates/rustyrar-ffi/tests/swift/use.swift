// Only checked by the compiler, in `ffi.rs`: the module can be imported, and its types fit Swift 6.

import CRustyRAR

final class Answers: Sendable {}

@MainActor
func extract(_ request: String, _ answers: Answers) -> String {
    // The callbacks run on other threads, so they must not belong to the main actor.
    let progress: @Sendable @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>) -> Void
    let on_progress: rr_progress_cb = { _, event in print(String(cString: event)) }
    progress = on_progress
    let conflict: rr_conflict_cb = { context, path in
        guard context != nil else { return RR_CONFLICT_SKIP }
        return path.pointee == 0 ? RR_CONFLICT_REPLACE : RR_CONFLICT_KEEP_BOTH
    }
    let job = rr_job_new()
    defer { rr_job_free(job) }
    let context = Unmanaged.passUnretained(answers).toOpaque()
    let reply = rr_call("extract", request, job, progress, conflict, context)
    defer { rr_string_free(reply) }
    let replace: rr_replace_cb = { context, path in context != nil && path.pointee != 0 }
    rr_string_free(rr_call_checked("extract", request, job, progress, conflict, replace, context))
    rr_string_free(rr_call_checked("extract", request, job, nil, nil, nil, nil))
    return String(cString: reply)
}
