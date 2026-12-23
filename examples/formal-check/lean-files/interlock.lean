-- A pump and its suction valve. The safety rule: the pump never runs with the valve closed.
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

-- The controller's commands: each one maps a state to the next.
def startPump (p : Plant) : Plant := if p.valve = Valve.opened then { p with pump := Pump.running } else p
def closeValve (p : Plant) : Plant := { valve := Valve.closed, pump := Pump.stopped }
def openValve (p : Plant) : Plant := { p with valve := Valve.opened }

-- Every command keeps every safe state safe: each of the four states checked.
theorem interlock_start_safe : ∀ v pu, safe ⟨v, pu⟩ → safe (startPump ⟨v, pu⟩) := by
  intro v pu; cases v <;> cases pu <;> decide
theorem interlock_close_safe : ∀ v pu, safe ⟨v, pu⟩ → safe (closeValve ⟨v, pu⟩) := by
  intro v pu; cases v <;> cases pu <;> decide
theorem interlock_open_safe : ∀ v pu, safe ⟨v, pu⟩ → safe (openValve ⟨v, pu⟩) := by
  intro v pu; cases v <;> cases pu <;> decide
