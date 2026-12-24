# ADR-0005: Evaluate Ash as the application foundation; stay upstream by default

Status: proposed adoption direction under ELZ-015; production adoption requires
the boundary checks described below.

## Context

The owner wants reusable Pieces for SaaS, money, users, tasks and agents, with
upstream implementations supplying existing functionality. The owner agrees
to an Ash proof-of-fit and asks us to consider it as the foundation. The owner
also authorizes forks of MIT libraries under balungpisah when modifications
are needed, explicitly retaining upstream when no modification is needed.

## Decision

Make Ash the preferred candidate for the **application action/resource
foundation**. Evaluate its resource actions, authorization, multitenancy and
extensions before authoring corresponding Elzoo mechanisms. This is not a
decision to require Ash in every source bundle or make an Ash Resource the
universal representation of an Operator, Unit or Port.

There are complementary responsibilities:

- Cure supplies selected pure decisions with selected laws when useful.
- Ash supplies declared application actions, resource lifecycle and policies;
  its persistence and job extensions are evaluated at their own boundaries.
- Elixir/OTP supplies execution and supervision. Reactor is a workflow
  execution candidate, not an assumed durable job or universal kernel.
- Elzoo supplies the missing policy, explicit composition Contracts, source
  distribution and evidence ledger. Consumers own their chosen dependencies.

On a non-transactional store, decide create authorization from input and
context before insertion. Recheck tool access at dispatch even when the
caller has a cached descriptor from discovery.

An Ash-based Assembly may directly use public Ash APIs. Do not invent a wrapper
that merely renames them. An actual Cure/Elixir value or Effect translation
earns an Adapter when needed. Do not duplicate a resource's state-transition
policy in Cure merely to attach a proof to a different implementation.

Use upstream releases unless a concrete modification requires a maintained
fork. The experiment used upstream Ash releases. Under the [fork policy](../development/08-upstream-and-forks.md),
MIT source and notices stay MIT and Elzoo-owned source stays Apache-2.0.

## Evidence boundary

The retired ELZ-015 experiment exercised the same create, read and complete
actions through direct calls and local AshAi tools. Selecting a tenant did
not grant access. Policies checked the actor’s tenant and role supplied by
the trusted host, including in a supervised task with explicit context.
Members could create and read work in their tenant. Only workers could
complete it. A second completion using a freshly read record failed.

The host supplied trusted Elixir code that could bypass framework
authorization. The policies checked untrusted arguments and did not sandbox
code running in the VM.

These were sequential tests against volatile ETS. They did not establish
safe concurrent transitions, authentication, crash recovery or production
tenant isolation. AshAi brought AshJsonApi and Phoenix into the dependency
graph even for local calls. No live model or MCP server was involved.

The [admission example](../operational-contracts.md#concrete-experiment-and-limits)
records the ELZ-016 control tests. [ELZ-009](https://github.com/balungpisah/elzoo/blob/403fc7766b8082db07ab46fc21b2d20fc2685198/docs/work/ELZ-009.md) records the
AshPostgres comparison (K1–K5 and K8) and the loss of Reactor progress on
restart. [ELZ-010](https://github.com/balungpisah/elzoo/blob/403fc7766b8082db07ab46fc21b2d20fc2685198/docs/work/ELZ-010.md) records AshOban triggers (A1–A4)
and a completed Reactor step running again on job retry (O9). These historical
comparisons no longer run in CI. The root Oban and Cure probes remain.

The final lockfile at `403fc776` pinned Ash 3.40.1, AshAi 1.5.6,
AshStateMachine 0.3.1, AshPostgres 2.16.0 and AshOban 0.10.3. The earlier
comparisons above record their own versions. [ELZ-015](https://github.com/balungpisah/elzoo/blob/403fc7766b8082db07ab46fc21b2d20fc2685198/docs/work/ELZ-015.md)
recorded compiler warnings in some upstream packages on Elixir 1.20.4 and OTP 29.1.2.
Only the experiment’s own modules had to compile without warnings.

## Admission before production use

First evaluate AshPostgres and AshOban for a concrete durable Assembly. Require
transactional transition/concurrency checks, actor/tenant propagation from
real authentication, rollback and crash/retry recovery, and safe handling of
unknown external outcomes. Tool exposure must enforce current authority and
any exact-action approval at dispatch. A state machine alone does not supply
durable Work Item/Run/Attempt orchestration.

Copy a selected Ash Recipe into an independent consumer, including its required
configuration/migrations, and run its tests before adding a ready ledger entry.
If a needed pure decision uses Cure, exercise its real call/translation from
an Ash action before claiming that combination. Library DSL validation, tests
and upstream contracts remain distinct from formal proofs.

## Consequences for the task sequence

ELZ-002/003 still define typed pure composition and message contracts, but must
not build a competing resource/action framework. ELZ-009 selected Ecto SQL
with Postgrex and ELZ-010 selected direct Oban integration. Other extensions
remain research candidates.
