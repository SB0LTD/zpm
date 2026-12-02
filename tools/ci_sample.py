"""Choose one CI test reproducibly or rotate through a shuffled cycle."""

import argparse
import hashlib


def select(lanes, key=None, run_number=None):
    if not lanes or len(set(lanes)) != len(lanes):
        raise ValueError("expected a nonempty list of distinct lanes")
    if (key is None) == (run_number is None):
        raise ValueError("provide exactly one of key and run_number")

    slot = 0
    if run_number is not None:
        if run_number < 1:
            raise ValueError("run number must be positive")
        cycle, slot = divmod(run_number - 1, len(lanes))
        key = f"rotation:{cycle}"
    else:
        key = f"sample:{key}"

    order = sorted(lanes, key=lambda lane: hashlib.sha256(f"{key}\0{lane}".encode()).digest())
    return order[slot]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--key", help="candidate commit SHA")
    source.add_argument("--run-number", type=int, help="run number of the schedule-only workflow")
    parser.add_argument("lanes", nargs="+")
    args = parser.parse_args()
    try:
        print(select(args.lanes, args.key, args.run_number))
    except ValueError as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
