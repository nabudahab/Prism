// The held access waits for queue space, an uncovered forwarding overlap,
// or an empty queue before uncached access. Maintenance and lock acquisition
// also wait for an empty queue. Observe this predicate throughout a drain.
    wire queue_probe = 1'b1;
    wire queue_enabled = `PRISM_PROFILE_CACHE.QUEUED;
    wire queue_access_wait = data_pending &&
        (`PRISM_PROFILE_CACHE.uncached ||
         (`PRISM_PROFILE_DATA.write_enable && `PRISM_PROFILE_CACHE.queue_full) ||
         (`PRISM_PROFILE_DATA.read_enable && `PRISM_PROFILE_CACHE.queue_overlap && !`PRISM_PROFILE_CACHE.queue_covered));
    assign active[store_queue_wait] = queue_enabled && !`PRISM_PROFILE_CACHE.queue_empty &&
        (queue_access_wait || (`PRISM_PROFILE_DATA.clean && fence_blocked) || lock_wait);
