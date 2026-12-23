#!/usr/bin/env python3
"""Says where Qodana found something, one line a finding: rule, severity, file and line.

Usage: print-qodana-findings.py <results folder>

Never the message or the snippet: the log of this repository is public, and a real finding would name a real secret.
The exit code is 0 whatever it reads: the scan has already decided whether the job fails.
"""
import json
import pathlib
import sys


def printable(value):
    # One line, and no character a file name could use to start a workflow command of its own.
    return ''.join(c if c.isprintable() else '?' for c in str(value))


def findings(sarif):
    for run in sarif.get('runs') or []:
        for result in run.get('results') or []:
            # A result of an older scan that is gone now.
            if result.get('baselineState') == 'absent':
                continue
            severity = (result.get('properties') or {}).get('qodanaSeverity') or result.get('level') or '?'
            for location in result.get('locations') or [{}]:
                physical = location.get('physicalLocation') or {}
                uri = (physical.get('artifactLocation') or {}).get('uri') or '?'
                line = (physical.get('region') or {}).get('startLine') or '?'
                parts = (result.get('ruleId') or '?', severity, uri, line)
                yield 'finding: %s | %s | %s:%s' % tuple(printable(part) for part in parts)


def main():
    if len(sys.argv) != 2:
        sys.exit('one argument: the results folder')
    report = pathlib.Path(sys.argv[1]) / 'qodana.sarif.json'
    try:
        lines = list(findings(json.loads(report.read_text(encoding='utf-8'))))
    except (OSError, ValueError, AttributeError, TypeError) as error:
        print('findings cannot be listed: %s' % type(error).__name__)
        return
    for line in lines:
        print(line)
    print('%d finding location(s)' % len(lines))


if __name__ == '__main__':
    main()
