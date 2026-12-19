#endif
int main(void) {
    @autoreleasepool {
        if (@available(macOS 26.0, *)) {
            NSError *revoked = [NSError errorWithDomain:@"MTL4CommandQueueErrorDomain"
                                                   code:(NSInteger)MTL4CommandQueueErrorAccessRevoked
                                               userInfo:@{NSLocalizedDescriptionKey: @"revoked"}];
            // Retired compute queue gen=1 callback after replacement to gen=2 must be ignored.
            atomic_store(&mtl4_queue_gen, 2);
            atomic_store(&mtl4_recover_pending, 0);
            assert(mtl4_note_fault_gen("submit", 99, 1, revoked) == 0);
            assert(mtl4_take_recover(&mtl4_recover_pending, 2) == 0);
            // Preempted gen=1 token written after replacement to gen=2 must be discarded.
            mtl4_arm_recover(&mtl4_recover_pending, 1, 2);
            assert(mtl4_take_recover(&mtl4_recover_pending, 2) == 0);
            // Stale gen=1 token must not block current gen=2 callback from arming recovery.
            mtl4_arm_recover(&mtl4_recover_pending, 1, 2);
            assert(mtl4_note_fault_gen("submit", 101, 2, revoked) == 0);
            assert(mtl4_take_recover(&mtl4_recover_pending, 2) == 2);

            // Same isolation for display queue callbacks and pending tokens.
            atomic_store(&mtl4_disp_gen, 2);
            atomic_store(&mtl4_disp_recover_pending, 0);
            assert(mtl4_note_fault_gen("present_real", 10, 1, revoked) == 0);
            assert(mtl4_take_recover(&mtl4_disp_recover_pending, 2) == 0);
            mtl4_arm_recover(&mtl4_disp_recover_pending, 1, 2);
            assert(mtl4_take_recover(&mtl4_disp_recover_pending, 2) == 0);
            mtl4_arm_recover(&mtl4_disp_recover_pending, 1, 2);
            assert(mtl4_note_fault_gen("present_real", 11, 2, revoked) == 0);
            assert(mtl4_take_recover(&mtl4_disp_recover_pending, 2) == 2);
        }
    }
    return 0;
}
