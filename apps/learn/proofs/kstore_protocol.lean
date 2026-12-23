/-
  The learning store's write protocol (eAgent apps/learn, learn_kstore), as an abstract
  transition system, and what it guarantees. The Erlang module learn_kstore_protocol is
  this model transcribed; learn_kstore follows it for every knowledge write, and a test
  runs the Erlang transitions over every sequence of events up to a length against the
  same invariant. Lean proves the model; the Erlang code's conformance is tested, not
  proved.

  State: rev, how many knowledge writes; saved, the latest write the store's snapshot
  holds; unsaved, what learn_kstore:status/1 reports; acked, the writes answered ok.
  Events: a write whose snapshot succeeds or fails; a periodic snapshot (all writes so
  far) that succeeds or fails.

  From a review of eAgent's memory (20 December 2026): an acknowledged write is never
  newer than the last persisted one, and a pending one is never reported as kept.
-/

namespace EagentKstore

structure St where
  rev : Nat
  saved : Nat
  unsaved : Bool
  acked : List Nat

inductive Ev where
  | write (ok : Bool)
  | snapshot (ok : Bool)

def step (s : St) : Ev → St
  | .write true => { rev := s.rev + 1, saved := s.rev + 1, unsaved := false, acked := (s.rev + 1) :: s.acked }
  | .write false => { s with rev := s.rev + 1, unsaved := true }
  | .snapshot true => { s with saved := s.rev, unsaved := false }
  | .snapshot false => s

def init : St := { rev := 0, saved := 0, unsaved := false, acked := [] }

/-- Saved is never ahead of what was written; every write answered ok is saved; the status
    says unsaved exactly when some write is not saved. -/
def Inv (s : St) : Prop :=
  s.saved ≤ s.rev ∧ (∀ a ∈ s.acked, a ≤ s.saved) ∧ (s.unsaved = false ↔ s.saved = s.rev)

theorem eagent_kstore_init : Inv init := by
  refine ⟨Nat.le_refl 0, ?_, ?_⟩
  · intro a h
    simp [init] at h
  · simp [init]

theorem eagent_kstore_step (s : St) (e : Ev) (h : Inv s) : Inv (step s e) := by
  obtain ⟨h1, h2, h3⟩ := h
  cases e with
  | write ok =>
    cases ok with
    | true =>
      refine ⟨Nat.le_refl _, ?_, ?_⟩
      · intro a ha
        simp only [step, List.mem_cons] at ha
        rcases ha with ha | ha
        · simp [step, ha]
        · have := h2 a ha
          simp only [step]
          omega
      · simp [step]
    | false =>
      refine ⟨?_, ?_, ?_⟩
      · simp only [step]
        omega
      · intro a ha
        simp only [step] at ha ⊢
        exact h2 a ha
      · simp only [step]
        constructor
        · intro hc; cases hc
        · intro hc; omega
  | snapshot ok =>
    cases ok with
    | true =>
      refine ⟨Nat.le_refl _, ?_, ?_⟩
      · intro a ha
        simp only [step] at ha ⊢
        have := h2 a ha
        omega
      · simp [step]
    | false =>
      exact ⟨h1, h2, h3⟩

/-- Over any sequence of events from the start. -/
theorem eagent_kstore_run (es : List Ev) : Inv (es.foldl step init) := by
  have key : ∀ (es : List Ev) (s : St), Inv s → Inv (es.foldl step s) := by
    intro es
    induction es with
    | nil => intro s h; simpa using h
    | cons e es ih => intro s h; exact ih (step s e) (eagent_kstore_step s e h)
  exact key es init eagent_kstore_init

/-- A write answered ok stays answered: no event takes an acknowledgement back. -/
theorem eagent_kstore_acked_kept (s : St) (e : Ev) (a : Nat) (h : a ∈ s.acked) :
    a ∈ (step s e).acked := by
  cases e with
  | write ok => cases ok <;> simp [step, h]
  | snapshot ok => cases ok <;> simp [step, h]

/-- Saved never goes back. -/
theorem eagent_kstore_saved_monotone (s : St) (e : Ev) (h : Inv s) : s.saved ≤ (step s e).saved := by
  obtain ⟨h1, _, _⟩ := h
  cases e with
  | write ok => cases ok <;> simp [step] <;> omega
  | snapshot ok => cases ok <;> simp [step] <;> omega

end EagentKstore
