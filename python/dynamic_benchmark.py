"""Run and verify a paired RMS time-domain experiment on the ANDES Kundur case."""

import argparse
import hashlib
import json
import platform
from dataclasses import dataclass
from importlib.metadata import version
from pathlib import Path
from tempfile import TemporaryDirectory

import andes
import numpy as np

CASE = "kundur/kundur_full.xlsx"


@dataclass(frozen=True)
class Opening:
    line: str
    time_s: float


def simulate(case, schedule, duration, step, pycode):
    system = andes.load(
        str(case), setup=False, no_output=True, default_config=True,
        no_undill=True, pycode_path=pycode,
    )
    if system is None:
        raise RuntimeError(f"Could not load {case}")
    # ANDES 2.0's public undill() falls back to unbounded workers on cache failure.
    if not system.codegen._load_calls():
        raise RuntimeError("Could not load the locally generated ANDES equations")
    # Use the published electrical and control models with an explicit disturbance schedule.
    for model in (system.Toggle, system.Fault, system.Alter):
        for key in model.idx.v:
            model.set("u", key, 0)
    line_ids = list(system.Line.idx.v)
    initial_status = np.asarray(system.Line.u.v, dtype=int)
    for opening in schedule:
        if opening.line not in line_ids or initial_status[line_ids.index(opening.line)] != 1:
            raise ValueError(f"Unknown or offline benchmark line {opening.line}")
        system.add("Toggle", model="Line", dev=opening.line, t=opening.time_s)

    if not system.setup() or not system.PFlow.run():
        raise RuntimeError("ANDES power-flow initialization failed")
    config = system.TDS.config
    config.tf = duration
    config.tstep = step
    config.method = "trapezoid"
    config.no_tqdm = 1
    system.TDS.init()
    if not system.TDS.test_ok:
        raise RuntimeError("ANDES initialization residual failed its acceptance threshold")
    init_residual = float(np.max(np.abs(system.dae.fg)))
    # An explicitly initialized TDS.run resumes at the first positive step.
    system.dae.store()

    applied = []
    native_toggle = system.Toggle.t.callback

    def observe_switch(is_time):
        before = system.Line.u.v.copy()
        changed = native_toggle(is_time)
        after = system.Line.u.v
        for i in np.flatnonzero(before != after):
            applied.append({
                "line": line_ids[i],
                "time_s": float(system.dae.t),
                "from": int(before[i]),
                "to": int(after[i]),
            })
        return changed

    system.Toggle.t.callback = observe_switch
    if not system.TDS.run(no_summary=True) or system.exit_code:
        raise RuntimeError(f"ANDES stopped before {duration:g} s at {float(system.dae.t):g} s: "
                           f"{system.TDS.err_msg}")
    if len(applied) != len(schedule) or any(
        (record["line"], record["from"], record["to"]) != (requested.line, 1, 0)
        or abs(record["time_s"] - requested.time_s) > 1e-12
        for record, requested in zip(applied, schedule)
    ):
        raise RuntimeError("Actual native switch writes differ from the opening schedule")

    timeseries = system.dae.ts
    times = timeseries.t
    buses = system.Bus
    machines = system.GENROU
    nominal = np.asarray(machines.fn.v)
    frequency = timeseries.x[:, machines.omega.a] * nominal
    voltage = timeseries.y[:, buses.v.a]
    rotor_angle = timeseries.x[:, machines.delta.a]
    bus_angle = timeseries.y[:, buses.a.a]
    if (len(times) < 2 or times[0] != 0 or abs(times[-1] - duration) > 1e-12
            or np.any(np.diff(times) <= 0) or np.max(np.diff(times)) > step + 1e-10
            or not all(np.isfinite(series).all()
                       for series in (times, frequency, voltage, rotor_angle, bus_angle))):
        raise RuntimeError(
            f"Invalid ANDES trace coverage ({len(times)} samples, "
            f"first={times[0] if len(times) else None}, last={times[-1] if len(times) else None})"
        )
    online = np.broadcast_to(initial_status, (len(times), len(line_ids))).copy()
    for event in applied:
        if not np.any(times == event["time_s"]) or not np.any(times > event["time_s"]):
            raise RuntimeError("Missing samples at or after the native switching instant")
        # ANDES stores the solved state before calling its switching routine.
        online[times > event["time_s"], line_ids.index(event["line"])] = event["to"]
    np.testing.assert_array_equal(online[-1], system.Line.u.v)

    # Verify the recorded angle and frequency against the machine kinematic equation.
    increments = np.pi * np.diff(times)[:, None] * (
        frequency[:-1] + frequency[1:] - 2 * nominal
    )
    kinematic_error = float(np.max(np.abs(rotor_angle[1:] - rotor_angle[0]
                                         - np.cumsum(increments, axis=0))))
    if kinematic_error > 1e-6:
        raise RuntimeError(f"Angle/frequency kinematic residual is {kinematic_error:g} rad")

    return {
        "time_s": times, "bus_id": np.asarray(buses.idx.v, dtype=str),
        "vm_pu": voltage, "bus_angle_rad": bus_angle,
        "machine_id": np.asarray(machines.idx.v, dtype=str),
        "machine_bus_id": np.asarray(machines.bus.v, dtype=str),
        "rotor_angle_rad": rotor_angle, "rotor_frequency_hz": frequency,
        "nominal_frequency_hz": nominal,
        "line_id": np.asarray(line_ids, dtype=str), "line_online": online,
    }, {
        "samples": len(times),
        "max_step_s": float(np.max(np.diff(times))),
        "initialization_residual_max": init_residual,
        "rotor_kinematic_error_rad": kinematic_error,
        "switch_writes": applied,
        "minimum_bus_voltage_pu": float(np.min(voltage)),
        "maximum_rotor_frequency_deviation_hz": float(np.max(np.abs(frequency - nominal))),
    }


def aligned_error(left, right, mask):
    if not np.any(mask):
        raise ValueError("No trace samples outside the switching neighbourhoods")
    query = left["time_s"][mask]
    return {
        field: float(max(
            np.max(np.abs(values[mask] - np.interp(query, right["time_s"], reference)))
            for values, reference in zip(left[field].T, right[field].T, strict=True)
        ))
        for field in ("vm_pu", "rotor_frequency_hz")
    }


def benchmark(destination, initial, intervention, duration, step):
    if destination.exists():
        raise FileExistsError(f"Choose a new output directory: {destination}")
    if (
        not np.isfinite([initial.time_s, intervention.time_s, duration, step]).all()
        or not 0 < step <= 0.02
        or not 2 * step < initial.time_s < intervention.time_s < duration - 2 * step
        or intervention.time_s - initial.time_s <= 4 * step
        or step <= 2e-4
        or duration / step > 20_000
        or initial.line == intervention.line
    ):
        raise ValueError("Use two distinct online lines and increasing, well-separated times "
                         "inside the simulation horizon, with 0.0002 < step <= 0.02 s "
                         "and at most 20,000 nominal steps")
    case = Path(andes.get_case(CASE))
    designs = {
        "equilibrium": ((), step),
        "control": ((initial,), step),
        "intervention": ((initial, intervention), step),
        "control_refined": ((initial,), step / 2),
        "intervention_refined": ((initial, intervention), step / 2),
    }
    traces, runs = {}, {}
    with TemporaryDirectory(prefix="accfm-andes-") as pycode:
        generator = andes.System(default_config=True, no_undill=True, pycode_path=pycode)
        generator.prepare(quick=True, nomp=True)
        del generator
        for trial, (schedule, dt) in designs.items():
            traces[trial], runs[trial] = simulate(case, schedule, duration, dt, pycode)
    equilibrium = traces["equilibrium"]
    equilibrium_drift = {
        key: float(np.max(np.abs(equilibrium[key] - equilibrium[key][0])))
        for key in ("vm_pu", "rotor_frequency_hz")
    }
    if max(equilibrium_drift.values()) > 1e-6:
        raise RuntimeError(f"Undisturbed equilibrium drifted: {equilibrium_drift}")

    control, treatment = traces["control"], traces["intervention"]
    prefix = control["time_s"] < intervention.time_s - 2 * step
    prehistory = aligned_error(control, treatment, prefix)
    if max(prehistory.values()) > 1e-8:
        raise RuntimeError(f"Control and intervention differed before the opening: {prehistory}")
    treatment_effect = aligned_error(
        control, treatment, control["time_s"] > intervention.time_s + 2 * step
    )
    if max(treatment_effect.values()) < 1e-5:
        raise RuntimeError("No measured effect following the second line opening")

    refined_error = {}
    limits = {"vm_pu": 0.002, "rotor_frequency_hz": 0.003}
    for trial in ("control", "intervention"):
        times = traces[trial]["time_s"]
        outside = np.ones(times.shape, dtype=bool)
        for event in runs[trial]["switch_writes"]:
            outside &= abs(times - event["time_s"]) > 2 * step
        differences = aligned_error(traces[trial], traces[f"{trial}_refined"], outside)
        if any(value > limits[field] for field, value in differences.items()):
            raise RuntimeError(f"{trial} step refinement did not pass: {differences}")
        refined_error[trial] = differences

    report = {
        "schema_version": 1,
        "time_axis": "seconds",
        "case": CASE,
        "case_sha256": hashlib.sha256(case.read_bytes()).hexdigest(),
        "runner_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
        "runtime": {"python": platform.python_version(), **{
            pin: version(pin) for pin in ("andes", "numpy", "scipy", "kvxopt")
        }},
        "duration_s": duration, "nominal_step_s": step,
        "switch_sample": "pre-opening; the native callback switches after storage",
        "equilibrium_drift": equilibrium_drift,
        "matched_prehistory_max_error": prehistory,
        "post_intervention_max_difference": treatment_effect,
        "refinement_max_error": refined_error,
        "refinement_limits": limits,
        "trials": runs,
    }
    destination.mkdir(parents=True, exist_ok=False)
    for name, trace in traces.items():
        path = destination / f"{name}.npz"
        np.savez_compressed(path, **trace)
        runs[name]["file_sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
    (destination / "audit.json").write_text(
        json.dumps(report, indent=2, sort_keys=True, allow_nan=False) + "\n", encoding="utf-8"
    )
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--initial-line", default="Line_8")
    parser.add_argument("--initial-time", type=float, default=2.0)
    parser.add_argument("--intervention-line", default="Line_5")
    parser.add_argument("--intervention-time", type=float, default=3.0)
    parser.add_argument("--duration", type=float, default=6.0)
    parser.add_argument("--step", type=float, default=0.01)
    args = parser.parse_args()
    try:
        benchmark(args.output, Opening(args.initial_line, args.initial_time),
                  Opening(args.intervention_line, args.intervention_time), args.duration, args.step)
    except (ValueError, RuntimeError, FileExistsError) as error:
        parser.exit(1, f"{error}\n")
    print(args.output / "audit.json")


if __name__ == "__main__":
    main()
