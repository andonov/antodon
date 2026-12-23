-- The same plant with a broken command: closing the valve leaves the pump running.
inductive Valve where
  | opened | closed
  deriving DecidableEq, Repr

inductive Pump where
  | running | stopped
  deriving DecidableEq, Repr

structure Plant where
  valve : Valve
  pump  : Pump
  deriving DecidableEq, Repr

def safe (p : Plant) : Prop := p.pump = Pump.running → p.valve = Valve.opened

instance (p : Plant) : Decidable (safe p) := by unfold safe; infer_instance

def closeValveBroken (p : Plant) : Plant := { p with valve := Valve.closed }

-- The claim "closing keeps every safe state safe" is refuted by one state: valve open, pump running (safe),
-- after which the valve is closed with the pump still running (unsafe).
theorem broken_close_unsafe : ¬ (∀ v pu, safe ⟨v, pu⟩ → safe (closeValveBroken ⟨v, pu⟩)) := by
  intro h
  exact absurd (h Valve.opened Pump.running (by decide)) (by decide)
