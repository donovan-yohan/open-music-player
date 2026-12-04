// Test registration follows the requested build profile, not the production
// platform predicate. A broken default must fail the macOS cases, not hide them.
const signedQueueInBuild =
    bool.fromEnvironment('SOUNDQ_SIGNED_QUEUE_TRANSPORT', defaultValue: true);
const signedQueuePlayedInBuild =
    bool.fromEnvironment('SOUNDQ_SIGNED_QUEUE_PLAYED', defaultValue: true);
