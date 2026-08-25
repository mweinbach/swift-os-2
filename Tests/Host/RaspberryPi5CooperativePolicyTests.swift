@main
struct RaspberryPi5CooperativePolicyTests {
    static func main() {
        selectsExactlyOneBlockingBootstrapPerPass()
        prioritizesBootUpdateRecoveryBeforeNetwork()
        persistsBootEvidenceBeforeBlockingNetworkBootstrap()
        blocksNetworkUntilTrialProbationIsReleased()
        permitsSteadyNetworkAndOneStorageStepTogether()
        adoptsWatchdogOnlyForObservedTryBootPayload()
        suppressesWatchdogServiceUntilDurableTrialHealth()
        reportsFlushAndLossMarkersExactlyOnce()
        print("Raspberry Pi 5 cooperative policy: 8 groups passed")
    }

    private static func adoptsWatchdogOnlyForObservedTryBootPayload() {
        expect(
            RaspberryPi5WatchdogBootPolicy.requiresAdoption(
                payloadWasTryBoot: true
            ),
            "firmware-observed tryboot payload did not require adoption"
        )
        expect(
            !RaspberryPi5WatchdogBootPolicy.requiresAdoption(
                payloadWasTryBoot: false
            ),
            "stable payload was allowed to touch watchdog MMIO"
        )
        expect(
            !RaspberryPi5WatchdogBootPolicy.requiresAdoption(
                payloadWasTryBoot: nil
            ),
            "non-payload or missing firmware identity required adoption"
        )
    }

    private static func suppressesWatchdogServiceUntilDurableTrialHealth() {
        var normal = RaspberryPi5WatchdogProbationPolicy(
            isTryBootCandidate: false
        )
        expect(normal.serviceAction == .inactive,
               "normal boot gained watchdog service authority")
        expect(!normal.releaseAfterDurableCandidateHealth(),
               "normal boot manufactured a trial-health release")

        var trial = RaspberryPi5WatchdogProbationPolicy(
            isTryBootCandidate: true
        )
        expect(
            trial.serviceAction == .suppressDuringTrialProbation,
            "tryboot candidate could extend its rollback window"
        )
        expect(trial.releaseAfterDurableCandidateHealth(),
               "durable candidate health did not release probation")
        expect(trial.serviceAction == .programService,
               "healthy candidate remained rollback-bound")
        expect(!trial.releaseAfterDurableCandidateHealth(),
               "candidate health released probation more than once")
    }

    private static func selectsExactlyOneBlockingBootstrapPerPass() {
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: false,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .storageBootstrap,
            "network ran before signed-volume bootstrap resolved"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: true,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .networkBootstrap,
            "recovery ran in the blocking network-bootstrap pass"
        )
    }

    private static func prioritizesBootUpdateRecoveryBeforeNetwork() {
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: true,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .storageCritical,
            "deferred RP1 bootstrap preempted stable A/B reconciliation"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: true,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: true,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .storageCritical,
            "deferred RP1 bootstrap preempted tryboot candidate health"
        )
    }

    private static func persistsBootEvidenceBeforeBlockingNetworkBootstrap() {
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .storageBootEvidence,
            "blocking network bootstrap ran before any boot evidence was durable"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: true,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .networkBootstrap,
            "durable current-boot evidence did not release network bootstrap"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: false,
                bootUpdatePending: false,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .networkBootstrap,
            "faulted storage without write authority permanently blocked network"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: false,
                networkHasWork: false
            ) == .storageBootEvidence,
            "pending SwiftFS work preempted the first durable boot record"
        )
    }

    private static func blocksNetworkUntilTrialProbationIsReleased() {
        var probation = RaspberryPi5WatchdogProbationPolicy(
            isTryBootCandidate: true
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: probation.isTrialProbationActive,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .storageCritical,
            "network consumed an unreplenishable candidate watchdog window"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: false,
                bootUpdatePending: false,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: probation.isTrialProbationActive,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .idle,
            "failed candidate storage authorized blocking network work"
        )
        expect(
            probation.releaseAfterDurableCandidateHealth(),
            "durable candidate health did not release network quarantine"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: true,
                trialWatchdogProbationActive: probation.isTrialProbationActive,
                networkBootstrapDeferred: true,
                networkHasWork: true
            ) == .networkBootstrap,
            "network remained starved after candidate health became durable"
        )
    }

    private static func permitsSteadyNetworkAndOneStorageStepTogether() {
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: true,
                bootUpdatePending: false,
                bootEvidenceDurable: true,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: false,
                networkHasWork: true
            ) == .steadyState,
            "steady network/recovery work was unnecessarily serialized"
        )
        expect(
            RaspberryPi5CooperativePolicy.action(
                storageBootstrapResolved: true,
                storageHasWork: false,
                bootUpdatePending: false,
                bootEvidenceDurable: false,
                trialWatchdogProbationActive: false,
                networkBootstrapDeferred: false,
                networkHasWork: false
            ) == .idle,
            "empty service pass did not idle"
        )
    }

    private static func reportsFlushAndLossMarkersExactlyOnce() {
        var policy = RaspberryPi5StorageReportingPolicy()
        expect(!policy.hasDurableBootEvidence,
               "signed-volume recovery alone manufactured current-boot evidence")
        expect(policy.shouldReportFirstVolatileLoss(), "first loss was hidden")
        expect(!policy.hasDurableBootEvidence,
               "volatile log loss was mistaken for durable boot evidence")
        expect(policy.shouldReportFirstFlush(), "first flush marker was suppressed")
        expect(policy.hasDurableBootEvidence,
               "first synchronized append did not publish durable boot evidence")
        expect(!policy.shouldReportFirstFlush(), "flush marker fed itself")
        expect(!policy.shouldReportFirstFlush(), "later append emitted another marker")
        expect(!policy.shouldReportFirstVolatileLoss(), "loss marker repeated")
        expect(policy.hasDurableBootEvidence,
               "one-shot marker suppression revoked durable boot evidence")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() { fatalError(message) }
    }
}
