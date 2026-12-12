# Operational boundaries

Apply when a change introduces or alters a mechanism that can block, mutate,
constrain, or recover shared operations. A test edit alone does not trigger this
analysis. Other requests still use the decisive scenario and check-fitness rules.

These prompts expose in-scope failures, not automatic product obligations. Map
each boundary to a criterion scenario or a task-specific not-applicable reason in
Contract Review. Related scenarios may share a run. Preserve legitimate progress
while protecting against harm; stronger restrictions need an authorized outcome basis.

## Setup and action-specific readiness

Can each supported setup path reach readiness, including prerequisites the setup
must itself provision and their installation order? Identify the actions requiring
each prerequisite and the evidence authorizing them. Missing evidence blocks those
actions while independent authorized work remains possible. Interpret exit codes
and status messages by their documented contract: a reporting command's success
need not assert operational readiness.

## Reach and configuration

Use authorized sources to bound relevant entry points, sibling operations, and
long-running paths. Apply Universal coverage to the inventory and check mapping;
record unavailable context instead of assuming completeness.

Where configuration affects acceptance, specify omitted configuration's effective
behavior, relevant override classes, precedence/inheritance, and relevant invalid
or unsupported values. Derive their expected results from adopted requirements.
Group equivalent mechanisms with justification rather than testing every value or
setting/caller combination.

## Timeliness and lifecycle

Describe the starting state, trigger, observable transition, and required terminal
or actionable disposition. An acknowledgement establishes receipt, not necessarily
the action's intended effect. For repeated activation, name the protected invariant,
such as targeting, isolation, state reset, or resource release.

Check the complete detection, notification, and action chain under representative
load and production defaults. Ground timing boundaries in requirements or an agreed
derivation, not arbitrary polls, shortened test settings, or invented deadlines.

## Recovery and legitimate progress

After intervention, resource exhaustion, or repeated activation, exercise required
recovery or an explicit actionable safe disposition, including exhausted recovery
resources. Distinguish safe restart, diagnostic-evidence preservation, resumption,
and reuse of completed work. State which outcomes the request actually requires;
restart does not automatically imply checkpoint reuse.

When reuse is mandatory, specify eligible work, validity conditions, invalidation,
and a case that actually reuses valid work. Reject an always-rerun fallback when it
would defeat that requirement. Conversely, a safe-restart request alone does not
commission resumability. Evidence reuse during reassessment is not itself a product
requirement for checkpoint reuse.
