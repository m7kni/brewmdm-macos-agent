# Containment endpoint-log recorder construction residual

The containment executor is a separate, short-lived process. If it cannot
construct an endpoint-log recorder, its only durable reporting channel is the
endpoint-log stream whose construction just failed. Nothing consumes that
process's stdout or exit status programmatically, so it cannot report this
failure without adding a new inter-process or privilege path.

This is deliberately a documented residual, not an executor implementation
change. The control plane already knows which containment commands it issued;
silence where a containment report is expected is therefore a compensating
detection signal. Operators can enable device log streaming after the fact for
investigation. BrewMDM makes a documented best-effort observability claim on
user-controlled endpoints, not a claim that the executor can report through a
channel that failed before it existed.
