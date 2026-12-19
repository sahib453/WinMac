// The entry that sets the calling thread's scheduling class.
// One of the parts of ../bridge.m, which includes them all as one compiled unit.

struct thread_qos_args {
    u64 qos_class;
    u64 relative;
    u64 rt_period_ns;
    u64 rt_comp_ns;
    u64 rt_constraint_ns;
    u64 ok;
    u64 qos_rc;
    u64 rt_kr;
};

static NTSTATUS set_thread_qos(void *p)
{
    struct thread_qos_args *a = p;
    int rc = pthread_set_qos_class_self_np((qos_class_t)a->qos_class, (int)(int64_t)a->relative);
    a->qos_rc = (u64)(int64_t)rc;
    a->rt_kr = 0;
    int ok = (rc == 0);
    if (a->rt_period_ns > 0) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        double ns_to_abs = (double)tb.denom / (double)tb.numer;
        thread_time_constraint_policy_data_t tc;
        tc.period = (uint32_t)((double)a->rt_period_ns * ns_to_abs);
        tc.computation = (uint32_t)((double)a->rt_comp_ns * ns_to_abs);
        tc.constraint = (uint32_t)((double)a->rt_constraint_ns * ns_to_abs);
        tc.preemptible = 1;
        kern_return_t kr = thread_policy_set(
            pthread_mach_thread_np(pthread_self()),
            THREAD_TIME_CONSTRAINT_POLICY,
            (thread_policy_t)&tc,
            THREAD_TIME_CONSTRAINT_POLICY_COUNT
        );
        a->rt_kr = (u64)(int64_t)kr;
        if (kr == KERN_SUCCESS) ok = 1;
    } else if (!ok) {
        thread_precedence_policy_data_t prec;
        prec.importance = 31;
        kern_return_t kr = thread_policy_set(
            pthread_mach_thread_np(pthread_self()),
            THREAD_PRECEDENCE_POLICY,
            (thread_policy_t)&prec,
            THREAD_PRECEDENCE_POLICY_COUNT
        );
        a->rt_kr = (u64)(int64_t)kr;
        if (kr == KERN_SUCCESS) ok = 1;
    }
    a->ok = ok ? 1 : 0;
    return 0;
}
