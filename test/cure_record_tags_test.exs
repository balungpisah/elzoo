# SPDX-License-Identifier: Apache-2.0
defmodule Elzoo.CureRecordTagsTest do
  use ExUnit.Case, async: true

  # Frozen baseline of pre-existing cross-piece bare Cure sum-type constructor tag
  # collisions present at the introduction of this guard. Every entry pins the
  # exact defining path, declaration kind, and constructor arity so that:
  #   - no new colliding bare tag may enter the catalogue,
  #   - no new Piece/file may join an already-colliding tag,
  #   - no existing colliding tag may change kind or runtime arity, and
  #   - once a pre-existing collision is eliminated, its stale entry is pruned.
  @frozen_baseline_collisions %{
    :Admit => [
      {"pieces/delivery/effect-intent/cure/elzoo/effect_intent.cure", :ctor, 0},
      {"pieces/workflow/budget/cure/elzoo/budget.cure", :ctor, 1}
    ],
    :Admitted => [
      {"pieces/delivery/backpressure/cure/elzoo/backpressure.cure", :ctor, 0},
      {"pieces/delivery/trigger/cure/elzoo/schedule_occurrence.cure", :ctor, 2}
    ],
    :ClassRefused => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ClassUnknown => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :DispatchDone => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :DispatchNot => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :DispatchUnknown => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ErrorPermanent => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ErrorRetryable => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ErrorUnavailable => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ErrorUnclassified => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :Expired => [
      {"pieces/delivery/effect-intent/cure/elzoo/effect_intent.cure", :ctor, 0},
      {"pieces/workflow/bot-run-lifecycle/cure/elzoo/bot_run_lifecycle.cure", :ctor, 0},
      {"pieces/workflow/budget/cure/elzoo/budget.cure", :ctor, 1}
    ],
    :Missing => [
      {"pieces/delivery/effect-intent/cure/elzoo/effect_intent.cure", :ctor, 0},
      {"pieces/workflow/budget/cure/elzoo/budget.cure", :ctor, 0}
    ],
    :Open => [
      {"pieces/delivery/circuit-breaker/cure/elzoo/circuit_policy.cure", :ctor, 0},
      {"pieces/workflow/budget/cure/elzoo/budget.cure", :ctor, 2}
    ],
    :OutFailed => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :OutRejected => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :OutTimedOut => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :OutUnknown => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonAuthenticationFailed => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonCredentialsUnavailable => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonInputUnavailable => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonInvalidRequest => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonMalformedResponse => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonNotFound => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonOverloaded => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonPermissionDenied => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonProviderError => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonThrottled => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonTimeout => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonTooLarge => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :ReasonTransport => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :Refused => [
      {"pieces/delivery/effect-intent/cure/elzoo/effect_intent.cure", :ctor, 0},
      {"pieces/workflow/agent-loop/cure/elzoo/agent_loop.cure", :ctor, 0}
    ],
    :Released => [
      {"pieces/delivery/backpressure/cure/elzoo/backpressure.cure", :ctor, 0},
      {"pieces/delivery/trigger/cure/elzoo/schedule_occurrence.cure", :ctor, 0},
      {"pieces/workflow/budget/cure/elzoo/budget.cure", :ctor, 1}
    ],
    :Resume => [
      {"pieces/delivery/effect-intent/cure/elzoo/effect_intent.cure", :ctor, 0},
      {"pieces/state/recipe-store/cure/elzoo/recipe_store.cure", :ctor, 0},
      {"pieces/workflow/bot-run-lifecycle/cure/elzoo/bot_run_lifecycle.cure", :ctor, 0}
    ],
    :RunActive => [
      {"pieces/workflow/mid-run-input/cure/elzoo/mid_run_input.cure", :ctor, 0},
      {"pieces/workflow/state-machine/cure/elzoo/job_run.cure", :ctor, 0}
    ],
    :RunWaiting => [
      {"pieces/workflow/mid-run-input/cure/elzoo/mid_run_input.cure", :ctor, 0},
      {"pieces/workflow/state-machine/cure/elzoo/job_run.cure", :ctor, 0}
    ],
    :Settled => [
      {"pieces/delivery/trigger/cure/elzoo/schedule_occurrence.cure", :ctor, 1},
      {"pieces/workflow/budget/cure/elzoo/budget.cure", :ctor, 3}
    ],
    :StampAfter => [
      {"pieces/state/artifact/cure/elzoo/artifact.cure", :ctor, 0},
      {"pieces/state/lease/cure/elzoo/lease.cure", :ctor, 0}
    ],
    :StampBefore => [
      {"pieces/state/artifact/cure/elzoo/artifact.cure", :ctor, 0},
      {"pieces/state/lease/cure/elzoo/lease.cure", :ctor, 0}
    ],
    :StampSame => [
      {"pieces/state/artifact/cure/elzoo/artifact.cure", :ctor, 0},
      {"pieces/state/lease/cure/elzoo/lease.cure", :ctor, 0}
    ],
    :TagAdapterError => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0},
      {"pieces/integration/mcp-client/cure/elzoo/mcp_client_outcome.cure", :ctor, 0},
      {"pieces/integration/notification/cure/elzoo/notification_outcome.cure", :ctor, 0}
    ],
    :TagAuthenticationFailed => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0},
      {"pieces/integration/mcp-client/cure/elzoo/mcp_client_outcome.cure", :ctor, 0},
      {"pieces/integration/notification/cure/elzoo/notification_outcome.cure", :ctor, 0}
    ],
    :TagConnectionLost => [
      {"pieces/integration/mcp-client/cure/elzoo/mcp_client_outcome.cure", :ctor, 0},
      {"pieces/integration/notification/cure/elzoo/notification_outcome.cure", :ctor, 0}
    ],
    :TagCredentialsUnavailable => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0},
      {"pieces/integration/mcp-client/cure/elzoo/mcp_client_outcome.cure", :ctor, 0},
      {"pieces/integration/notification/cure/elzoo/notification_outcome.cure", :ctor, 0}
    ],
    :TagInputUnavailable => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :TagMalformedResponse => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0},
      {"pieces/integration/mcp-client/cure/elzoo/mcp_client_outcome.cure", :ctor, 0}
    ],
    :TagNotFound => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :TagOverloaded => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :TagPermissionDenied => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :TagProviderError => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :TagProviderInvalidRequest => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :TagProviderTimeout => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :TagProviderTooLarge => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0},
      {"pieces/integration/notification/cure/elzoo/notification_outcome.cure", :ctor, 0}
    ],
    :TagThrottled => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0},
      {"pieces/integration/notification/cure/elzoo/notification_outcome.cure", :ctor, 0}
    ],
    :TagTimeout => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0},
      {"pieces/integration/mcp-client/cure/elzoo/mcp_client_outcome.cure", :ctor, 0}
    ],
    :TagTooLarge => [
      {"pieces/integration/mcp-client/cure/elzoo/mcp_client_outcome.cure", :ctor, 0},
      {"pieces/integration/notification/cure/elzoo/notification_outcome.cure", :ctor, 0}
    ],
    :TagTransport => [
      {"pieces/integration/ai-audio/cure/elzoo/ai_audio_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-embedding/cure/elzoo/ai_embedding_outcome.cure", :ctor, 0},
      {"pieces/integration/ai-text/cure/elzoo/ai_text_outcome.cure", :ctor, 0}
    ],
    :Unknown => [
      {"pieces/delivery/circuit-breaker/cure/elzoo/circuit_policy.cure", :ctor, 0},
      {"pieces/domain/quota/cure/elzoo/quota.cure", :ctor, 0},
      {"pieces/workflow/tool-registry/cure/elzoo/tool_registry.cure", :ctor, 0}
    ]
  }

  @frozen_arity_mismatches [:Admit, :Admitted, :Expired, :Open, :Released, :Settled]

  test "all catalogue Cure record names are unique and do not collide with any constructor tag" do
    entries = catalogue_bare_tags!()
    records = Enum.filter(entries, &(&1.kind == :record))

    refute records == []

    record_duplicates =
      records
      |> Enum.group_by(& &1.tag, &{&1.path, &1.arity})
      |> Enum.filter(fn {_tag, defs} -> length(defs) > 1 end)

    assert record_duplicates == [],
           "duplicate Cure record tags across catalogue: #{inspect(record_duplicates)}"

    record_tags = MapSet.new(records, & &1.tag)

    record_vs_ctor =
      entries
      |> Enum.filter(&(&1.kind != :record and MapSet.member?(record_tags, &1.tag)))
      |> Enum.map(&{&1.tag, &1.kind, &1.path, &1.arity})

    assert record_vs_ctor == [],
           "Cure record tags collide with constructor tags: #{inspect(record_vs_ctor)}"
  end

  test "no new bare Cure record or constructor tag collisions enter the catalogue" do
    collisions = catalogue_bare_tags!() |> bare_tag_collisions()

    unexpected = unexpected_collisions(collisions, @frozen_baseline_collisions)

    assert unexpected == [],
           "unexpected bare Cure tag collisions (prefix new record/constructor names to keep runtime tags distinct): " <>
             inspect(unexpected)

    stale = stale_baseline_entries(collisions, @frozen_baseline_collisions)

    assert stale == [],
           "stale entries in @frozen_baseline_collisions (remove resolved collisions so they cannot regress): " <>
             inspect(stale)

    arity_mismatches =
      collisions
      |> Enum.filter(fn {_tag, defs} ->
        defs |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> length() > 1
      end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    assert arity_mismatches == @frozen_arity_mismatches
  end

  describe "bare-tag collision guard negative controls" do
    test "catches a new cross-piece bare record tag collision" do
      entries =
        extract_bare_tags!(
          """
          mod Elzoo.NegRecA
            rec SharedThing
              a: Int
          end
          """,
          "pieces/neg/a/cure/elzoo/a.cure"
        ) ++
          extract_bare_tags!(
            """
            mod Elzoo.NegRecB
              rec SharedThing
                b: Int
            end
            """,
            "pieces/neg/b/cure/elzoo/b.cure"
          )

      collisions = bare_tag_collisions(entries)
      assert [{:SharedThing, _}] = unexpected_collisions(collisions, %{})
    end

    test "catches a new cross-piece bare sum-constructor collision and arity mismatch" do
      entries =
        extract_bare_tags!(
          """
          mod Elzoo.NegSumA
            type OutcomeA =
              FreshTag
              | OtherA
          end
          """,
          "pieces/neg/a/cure/elzoo/a.cure"
        ) ++
          extract_bare_tags!(
            """
            mod Elzoo.NegSumB
              type OutcomeB = FreshTag(Int, Bool) | OtherB
            end
            """,
            "pieces/neg/b/cure/elzoo/b.cure"
          )

      collisions = bare_tag_collisions(entries)

      assert [
               {:FreshTag,
                [
                  {"pieces/neg/a/cure/elzoo/a.cure", :ctor, 0},
                  {"pieces/neg/b/cure/elzoo/b.cure", :ctor, 2}
                ]}
             ] = unexpected_collisions(collisions, %{})
    end

    test "catches a bare record colliding with a sum constructor across Pieces" do
      entries =
        extract_bare_tags!(
          """
          mod Elzoo.NegMixA
            rec MixedTag
              x: Int
          end
          """,
          "pieces/neg/a/cure/elzoo/a.cure"
        ) ++
          extract_bare_tags!(
            """
            mod Elzoo.NegMixB
              type MixedSum = MixedTag | Fallback
            end
            """,
            "pieces/neg/b/cure/elzoo/b.cure"
          )

      collisions = bare_tag_collisions(entries)

      assert [
               {:MixedTag,
                [
                  {"pieces/neg/a/cure/elzoo/a.cure", :record, 1},
                  {"pieces/neg/b/cure/elzoo/b.cure", :ctor, 0}
                ]}
             ] = unexpected_collisions(collisions, %{})
    end

    test "catches a new file joining a pre-existing frozen baseline colliding tag" do
      extra =
        extract_bare_tags!(
          """
          mod Elzoo.NegJoinOpen
            type Gate = Open | Shut
          end
          """,
          "pieces/neg/extra/cure/elzoo/gate.cure"
        )

      baseline_open = Map.fetch!(@frozen_baseline_collisions, :Open)

      entries =
        Enum.map(baseline_open, fn {path, kind, arity} ->
          %{tag: :Open, name: "Open", kind: kind, arity: arity, path: path}
        end) ++ extra

      collisions = bare_tag_collisions(entries)

      assert [{:Open, [{"pieces/neg/extra/cure/elzoo/gate.cure", :ctor, 0}]}] =
               unexpected_collisions(collisions, @frozen_baseline_collisions)
    end

    test "catches an arity change on a pre-existing frozen baseline colliding tag" do
      mutated_resume = [
        %{
          tag: :Resume,
          name: "Resume",
          kind: :ctor,
          arity: 1,
          path: "pieces/state/recipe-store/cure/elzoo/recipe_store.cure"
        },
        %{
          tag: :Resume,
          name: "Resume",
          kind: :ctor,
          arity: 0,
          path: "pieces/delivery/effect-intent/cure/elzoo/effect_intent.cure"
        }
      ]

      collisions = bare_tag_collisions(mutated_resume)

      assert [
               {:Resume, [{"pieces/state/recipe-store/cure/elzoo/recipe_store.cure", :ctor, 1}]}
             ] = unexpected_collisions(collisions, @frozen_baseline_collisions)
    end

    test "catches indexed GADT constructor collisions and OTP-normalized tag collisions" do
      entries =
        extract_bare_tags!(
          """
          mod Elzoo.NegGadtA
            type RelA indices (n: Int)
              rel_step : RelA(n)

            type WrapA = Ok(Int) | DoneA
          end
          """,
          "pieces/neg/a/cure/elzoo/a.cure"
        ) ++
          extract_bare_tags!(
            """
            mod Elzoo.NegGadtB
              type RelB indices (n: Int)
                rel_step : RelB(n)

              type WrapB = Ok | DoneB
            end
            """,
            "pieces/neg/b/cure/elzoo/b.cure"
          )

      collisions = bare_tag_collisions(entries)
      unexpected = unexpected_collisions(collisions, %{})
      assert Map.new(unexpected) |> Map.keys() |> Enum.sort() == [:ok, :rel_step]
    end

    test "ignores comments, string literals, opaque types, and type aliases" do
      entries =
        extract_bare_tags!(
          """
          mod Elzoo.NegIgnore
            # rec FakeRecord
            # type FakeSum = FakeCtor | OtherFake
            opaque type HiddenHandle
            type AliasInt = Int

            fn sample() -> String = "rec FakeRecord\\ntype FakeSum = FakeCtor"
          end
          """,
          "pieces/neg/ignore/cure/elzoo/ignore.cure"
        )

      assert entries == []
    end
  end

  defp catalogue_bare_tags! do
    paths = Path.wildcard("pieces/**/*.cure") |> Enum.sort()
    refute paths == []

    Enum.flat_map(paths, fn path ->
      path |> File.read!() |> extract_bare_tags!(path)
    end)
  end

  defp extract_bare_tags!(source, path) do
    with {:ok, tokens} <- Cure.Compiler.Lexer.tokenize(source, emit_events: false),
         {:ok, ast} <- Cure.Compiler.Parser.parse(tokens, emit_events: false) do
      collect_declarations(ast, path)
    else
      {:error, reason} ->
        flunk("failed to parse Cure source #{path}: #{inspect(reason)}")
    end
  end

  defp collect_declarations({:container, meta, fields}, path) when is_list(meta) do
    case Keyword.get(meta, :container_type) do
      :struct ->
        name = Keyword.fetch!(meta, :name)
        [%{tag: runtime_tag(name), name: name, kind: :record, arity: length(fields), path: path}]

      :enum ->
        Enum.map(fields, &extract_enum_variant!(&1, path))

      :opaque ->
        []

      _other ->
        Enum.flat_map(fields, &collect_declarations(&1, path))
    end
  end

  defp collect_declarations({:indexed_type, _meta, ctors}, path) when is_list(ctors) do
    Enum.map(ctors, &extract_gadt_ctor!(&1, path))
  end

  defp collect_declarations({:block, _meta, children}, path) when is_list(children) do
    Enum.flat_map(children, &collect_declarations(&1, path))
  end

  defp collect_declarations(_other, _path), do: []

  defp extract_enum_variant!({:function_def, meta, _children}, path) do
    name = Keyword.fetch!(meta, :name)
    arity = meta |> Keyword.get(:params, []) |> length()
    %{tag: runtime_tag(name), name: name, kind: :ctor, arity: arity, path: path}
  end

  defp extract_enum_variant!({:variable, _meta, name}, path) when is_binary(name) do
    %{tag: runtime_tag(name), name: name, kind: :ctor, arity: 0, path: path}
  end

  defp extract_enum_variant!(other, path) do
    flunk("unexpected Cure enum variant AST in #{path}: #{inspect(other)}")
  end

  defp extract_gadt_ctor!({:gadt_ctor, meta, [sig]}, path) do
    name = Keyword.fetch!(meta, :name)
    arity = gadt_arity(sig)
    %{tag: runtime_tag(name), name: name, kind: :gadt_ctor, arity: arity, path: path}
  end

  defp extract_gadt_ctor!(other, path) do
    flunk("unexpected Cure indexed constructor AST in #{path}: #{inspect(other)}")
  end

  defp gadt_arity({:arrow_chain, _meta, elems}) when is_list(elems), do: max(length(elems) - 1, 0)
  defp gadt_arity(_), do: 0

  # Matches Cure.Elab.Emit.otp_tag/1: only Ok/Error/Some/None lower to lowercase
  # OTP atoms; all other record and constructor names erase to bare atoms.
  defp runtime_tag("Ok"), do: :ok
  defp runtime_tag("Error"), do: :error
  defp runtime_tag("Some"), do: :some
  defp runtime_tag("None"), do: :none
  defp runtime_tag(name) when is_binary(name), do: String.to_atom(name)

  defp bare_tag_collisions(entries) do
    entries
    |> Enum.group_by(& &1.tag, &{&1.path, &1.kind, &1.arity})
    |> Enum.reduce(%{}, fn {tag, defs}, acc ->
      if length(defs) > 1 do
        Map.put(acc, tag, Enum.sort(defs))
      else
        acc
      end
    end)
  end

  defp unexpected_collisions(collisions, baseline) do
    collisions
    |> Enum.flat_map(fn {tag, defs} ->
      case Map.fetch(baseline, tag) do
        :error ->
          [{tag, defs}]

        {:ok, allowed_defs} ->
          case defs -- allowed_defs do
            [] -> []
            extra -> [{tag, extra}]
          end
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp stale_baseline_entries(collisions, baseline) do
    baseline
    |> Enum.flat_map(fn {tag, expected_defs} ->
      case Map.fetch(collisions, tag) do
        :error ->
          [{tag, expected_defs}]

        {:ok, observed_defs} ->
          case expected_defs -- observed_defs do
            [] -> []
            missing -> [{tag, missing}]
          end
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end
end
