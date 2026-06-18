"""Align markdown table columns. Pure stdlib, no I/O beyond stdin/stdout."""

import sys


def align(rows: list[list[str]]) -> str:
    widths = [max(len(cell) for cell in col) for col in zip(*rows)]
    lines = []
    for row in rows:
        cells = [cell.ljust(width) for cell, width in zip(row, widths)]
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines)


def main() -> None:
    rows = [line.strip().strip("|").split("|") for line in sys.stdin if line.strip()]
    rows = [[cell.strip() for cell in row] for row in rows]
    if rows:
        print(align(rows))


if __name__ == "__main__":
    main()
