#!/bin/sh
# Run by LocalStack once it is ready. create-topic is idempotent.
set -eu

awslocal sns create-topic --name catalog-events
