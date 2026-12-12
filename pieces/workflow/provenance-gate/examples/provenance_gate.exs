# SPDX-License-Identifier: Apache-2.0
alias Elzoo.ProvenanceGate

{:allowed, :witnessed_held, :human_entered} =
  ProvenanceGate.confirm_mode_decision({:witnessed_confirm, true, true})

%{time: :human_entered, place: :ai_extracted_human_confirmed} =
  ProvenanceGate.resolve_slot_provenances(%{time: :human_entered, place: :ai_inferred})
