# A device's owner: a pump that its instance watches

A water pump sends its readings to eAgent. Its instance answers the operator from those readings, and watches them on
its own: when one leaves its normal range, the monitor opens an alert without calling the model, and the model is
asked once what is going on and what to do.

It runs on the [quickstart](../quickstart)'s two containers, so start that first (`docker compose up -d` there).

```sh
cd examples/device-owner
./try.sh          # about 5 minutes: a minute of normal running, a question, then a fault and its alert
```

- `profile.json`: the instance, with its metrics, each with a unit and a normal range, and its monitor checking every
  minute.
- `pump_sim.py`: the pump, using Python's standard library only. It sends pressure, flow and temperature every
  10 s (`POST /api/devices/pump-02/metrics`); `--fault clog` makes the intake clog.

A run (Qwen2.5-3B on the CPU):

```
== the operator asks
answer: The current pressure is 4.24 bar, the flow is 35.8 m³/h, and the temperature is 48.0 °C.
== the intake clogs (90 s); the monitor checks every minute, without the model
alert: pressure_bar = 1.23 bar (normal 3.0..5.5)
alert: temperature_c = 78.2 °C (normal None..65)
alert: flow_m3h = 15.5 m3/h (normal 25..45)

the instance's analysis (pressure_bar):
The temperature of Pump 02 has been excessively high at 78.2 °C over the last 2 minutes, ... The flow rate is also
below the normal range of 25 to 45 m³/h at 15.5 m³/h, and the pressure is below the normal range of 3.0 to 5.5 bar at
1.23 bar. Immediately check the pump for potential blockages, wear, or malfunctions ...
```

**What a 3-billion-parameter model gets wrong:** in the run above, the analysis quotes the pressure's range next to
the temperature. In earlier runs it copied the pressure value into the flow. The alerts don't depend on the model:
their values and ranges are the monitor's. A larger model on a GPU makes such slips far less often.

**Your own device:** report its readings to `POST /api/devices/<id>/metrics` (`{"metrics": {"name": value}}`), and
give the instance the same id as the device, so the metrics are its own: `device_metrics` called without a device
reads the instance's own device.
