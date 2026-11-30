#!/usr/bin/env python3
"""Paired RoomPrecision field accuracy and workflow-time analysis."""
import argparse
from collections import Counter, defaultdict
from statistics import mean, median
import math
from pathlib import Path
import random
import sys

from rp_package import json_bytes, read_json, require

RUN_MODES = {"phone_only", "external_control"}
METRICS = ("totalSeconds", "coverageFraction", "missedObjects", "expectedObjects",
           "missingRegions", "visitCount", "manualEntries", "supplementScans",
           "exportSeconds", "reworkSeconds", "peakMemoryMiB", "batteryPercent", "peakTemperatureC",
           "meshCompletenessFraction", "structureAccuracyFraction", "textureReviewFraction",
           "interactionSteps", "packageBytes", "scanSeconds", "processingSeconds")


def _positive(n, zero=False):
    return type(n) in (int, float) and math.isfinite(n) and (n >= 0 if zero else n > 0)


def _text(n):
    return isinstance(n, str) and bool(n.strip())


def _p95(values):
    return sorted(values)[math.ceil(len(values)*.95)-1] if values else None


def _errors(values):
    return dict(n=len(values), maeMM=mean(values), medianMM=median(values), p95MM=_p95(values),
                maxMM=max(values), spreadMM=max(values)-min(values)) if values else {"n": 0}


def _repeatability(series):
    ranges = [max(values)-min(values) for values in series.values() if len(values) >= 3]
    return dict(groups=len(ranges), medianRangeMM=median(ranges), p95RangeMM=_p95(ranges),
                maxRangeMM=max(ranges)) if ranges else {"groups": 0}


def _pair_groups(pairs, arms):
    buckets = defaultdict(list)
    keys, observations = set(), set()
    for trial in pairs:
        room, run, mode = (trial[k] for k in ("room", "pairId", "mode"))
        require(mode in RUN_MODES and all(_text(v) for v in (room, run, trial["material"], trial["roomType"],
                trial["device"], trial["referenceInstrument"], trial["lighting"], trial["thermalStart"],
                trial["route"], trial["operator"])), "missing matched experimental conditions")
        require(run not in keys, "duplicate paired session")
        keys.add(run)
        require(isinstance(trial["order"], list) and len(trial["order"]) == 2 and set(trial["order"]) == set(arms),
                "both capture arms and their order are required")
        require(trial["matchedRouteAndDuration"] is True, "route and capture duration must be matched")
        require(isinstance(trial["conditions"], list) and all(_text(x) for x in trial["conditions"]),
                "conditions should list glare/occlusions when present")
        readings = trial["readings"]
        require(isinstance(readings, list) and readings, "missing paired readings")
        references = set()
        for entry in readings:
            key, role = entry["id"], entry["role"]
            require(_text(key) and key not in references and role in ("calibration", "validation"), "invalid or duplicate measurement ID")
            references.add(key)
            reference_key = (room, entry["referenceId"])
            require(_text(reference_key[1]) and _positive(entry["referenceMM"]), "missing independent reference")
            observations.add((reference_key, role))
            require(isinstance(entry["valuesMM"], dict) and set(entry["valuesMM"]) == set(arms), "both arm readings must be present")
            for name, observation in entry["valuesMM"].items():
                require(observation is None or _positive(observation, True), f"invalid reading from {name}")
                if observation is None:
                    require(_text(entry.get("missingReasons", {}).get(name)), "missing readings need reasons")
        require(any(e["role"] == "validation" for e in readings), "no held-out points in session")
        require(set(trial["metrics"]) == set(arms), "paired run metrics incomplete")
        for metrics in trial["metrics"].values():
            require(set(metrics) <= set(METRICS), "unrecognized metric")
            require(_positive(metrics.get("totalSeconds")) and _positive(metrics.get("coverageFraction"), True)
                    and metrics["coverageFraction"] <= 1, "invalid time/coverage")
            require(type(metrics.get("expectedObjects")) is int and type(metrics.get("missedObjects")) is int
                    and 0 <= metrics["missedObjects"] <= metrics["expectedObjects"], "invalid object counts")
            require(all(v is None or _positive(v, True) for v in metrics.values()), "invalid run metric")
            require(all(metrics.get(k) is None or metrics[k] <= 1
                        for k in ("meshCompletenessFraction", "structureAccuracyFraction", "textureReviewFraction")),
                    "mesh, structure and texture quality fractions must be within 0–1")
        buckets[mode].append(trial)
    calibrating = {key for key, role in observations if role == "calibration"}
    validating = {key for key, role in observations if role == "validation"}
    require(not calibrating & validating, "same physical reference reused for calibration and held-out validation")
    return buckets


def _group(trials, arms, minimum, synthetic, bootstrap_n=1000):
    a, b = arms
    paired = defaultdict(list)
    strata = defaultdict(lambda: defaultdict(list))
    failures = defaultdict(Counter)
    attempts = 0
    rooms = Counter(t["room"] for t in trials)
    modes = {t["roomType"] for t in trials}
    orders = Counter(tuple(t["order"]) for t in trials)
    all_errors = defaultdict(list)
    repeated = {arm: defaultdict(list) for arm in arms}
    for trial in trials:
        for reading in trial["readings"]:
            if reading["role"] != "validation":
                continue
            attempts += 1
            condition = (trial["room"], reading["referenceId"], trial["device"], trial["route"], trial["operator"])
            errors = {}
            for key, value in reading["valuesMM"].items():
                if value is None:
                    failures[key][reading["missingReasons"][key]] += 1
                else:
                    errors[key] = abs(value-reading["referenceMM"])
                    all_errors[key].append(errors[key])
                    repeated[key][condition].append(value)
            if len(errors) == 2:
                pair = (errors[a], errors[b])
                paired[trial["room"]].append(pair)
                strata["room"][trial["room"]].append(pair)
                strata["material"][reading.get("material", trial["material"])].append(pair)
                distance = reading["referenceMM"]
                strata["distance"][("under_1m" if distance < 1000 else "1_to_3m" if distance <= 3000 else "over_3m")].append(pair)
                if "incidenceBand" in reading:
                    strata["incidence"][reading["incidenceBand"]].append(pair)
    complete = [pair for rows in paired.values() for pair in rows]

    def per_arm(values):
        return {arm: _errors([pair[i] for pair in values]) for i, arm in enumerate(arms)}

    common = per_arm(complete)
    improvement = None
    if complete and common[a]["p95MM"] > 0:
        improvement = 1 - common[b]["p95MM"]/common[a]["p95MM"]

    # Cluster bootstrap uses paired room blocks, preserving within-room
    # correlation rather than treating dimensions from the same scan as independent.
    bootstrap = []
    if len(paired) >= 3 and bootstrap_n:
        rng = random.Random(20261130)
        clusters = list(paired.values())
        for _ in range(bootstrap_n):
            samples = [p for group in rng.choices(clusters, k=len(clusters)) for p in group]
            left, right = zip(*samples)
            base = _p95(left)
            if base > 0:
                bootstrap.append(1-_p95(right)/base)
    sorted_boot = sorted(bootstrap)
    interval = [sorted_boot[int(q*(len(sorted_boot)-1))] for q in (.025, .975)] if sorted_boot else None
    medians = {
        arm: {key: median([m[key] for t in trials if (m := t["metrics"][arm]).get(key) is not None])
              for key in METRICS if any(t["metrics"][arm].get(key) is not None for t in trials)}
        for arm in arms
    }
    metric_counts = {arm: {key: sum(t["metrics"][arm].get(key) is not None for t in trials)
                           for key in METRICS} for arm in arms}
    rejected = {arm: sum(failures[arm].values())/attempts for arm in arms}
    omission = {}
    for arm in arms:
        expected = sum(t["metrics"][arm]["expectedObjects"] for t in trials)
        missed = sum(t["metrics"][arm]["missedObjects"] for t in trials)
        omission[arm] = missed/expected if expected else None
    time_delta = medians[b]["totalSeconds"]/medians[a]["totalSeconds"]-1
    enough = (len(rooms) >= minimum and min(rooms.values()) >= 3 and len(paired) == len(rooms)
              and len(orders) == 2 and len(modes) >= minimum
              and any({"reflective", "occluded"} & set(t["conditions"]) for t in trials))
    target = (improvement is not None and improvement >= .20 and time_delta <= .10
              and medians[b]["coverageFraction"] >= medians[a]["coverageFraction"] and rejected[b] <= rejected[a])
    state = "UNKNOWN" if synthetic or not enough else "PASS" if target else "FAIL"
    return dict(state=state, synthetic=synthetic, pairs=len(trials), attempts=attempts, pairedReadings=len(complete),
                rooms=dict(rooms), order={" then ".join(k): v for k, v in orders.items()}, common=common,
                allObserved={arm: _errors(all_errors[arm]) for arm in arms}, rejectedFraction=rejected,
                repeatability={arm: _repeatability(repeated[arm]) for arm in arms},
                missingReasons={arm: dict(failures[arm]) for arm in arms}, missedObjectFraction=omission,
                medianRunMetrics=medians, metricTrialCounts=metric_counts,
                timeChange=time_delta, relativeP95Improvement=improvement,
                bootstrapRoomInterval95=interval, enoughForPilot=enough,
                strata={k: {s: per_arm(v) for s, v in by_name.items()} for k, by_name in strata.items()})


def analyze(dataset, bootstrap_n=1000):
    require(type(dataset["schemaVersion"]) is int and dataset["schemaVersion"] == 1
            and type(dataset["synthetic"]) is bool
            and isinstance(dataset["arms"], list) and len(set(dataset["arms"])) == len(dataset["arms"]) == 2
            and all(_text(v) for v in dataset["arms"])
            and isinstance(dataset["pairs"], list) and 0 < len(dataset["pairs"]) <= 1024, "invalid paired benchmark schema")
    arms = dataset["arms"]
    modes = _pair_groups(dataset["pairs"], arms)
    groups = {mode: _group(trials, arms, 3, dataset["synthetic"], bootstrap_n) for mode, trials in modes.items()}
    return dict(schemaVersion=1, arms=arms, source="synthetic" if dataset["synthetic"] else "externally_measured",
                groups=groups, phoneOnlySuperiority=groups.get("phone_only", {}).get("state", "UNKNOWN"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dataset", type=Path)
    parser.add_argument("--output", type=Path)
    options = parser.parse_args()
    try:
        report = analyze(read_json(options.dataset))
        encoded = json_bytes(report) + b"\n"
        if options.output:
            options.output.write_bytes(encoded)
        else:
            sys.stdout.buffer.write(encoded)
    except (OSError, TypeError, ValueError, KeyError, OverflowError) as error:
        parser.exit(2, f"RoomPrecision benchmark: {error}\n")


if __name__ == "__main__":
    main()
