# lambda/parking

Python 3.12 handlers of the volume parking Step Function (#60), deployed by
`modules/parking` as three arm64 functions from the same zip. No dependencies
beyond the `boto3` of the runtime; there is no build step.

| File | Role |
| --- | --- |
| `parking_core.py` | Pure logic with no AWS access: plans, snapshot selection, the guard conditions, the lock matrix, `DataState` v1 |
| `awsio.py` | Lazy clients, error mapping (`TransientAwsError`, conditional failures) and DynamoDB helpers |
| `ops.py` | `${name}-parking-ops`, `handler(event)` dispatches on `event["op"]`: `acquire`, `inspect`, `poll_*`, `record_snapshots`, `create_volumes`, `finish`, `abort`, `fail`. It never deletes anything |
| `guard.py` | `${name}-parking-guard`, the only caller of `delete_volume` (`_delete_verified_volume`) |
| `retention_core.py` | Pure snapshot retention (#63): `plan_retention` keeps the latest verified, the restore source, the last N and one per day, and raises `RetentionInvariantError` instead of planning an unsafe delete |
| `retention.py` | `${name}-parking-retention`, `handler(event)` runs only in the reconcile under its lock, plans twice, renews the lock and deletes through the single guarded call in `_delete_expired_snapshot` |

Exception class names are the `Error` the state machine retries or catches:
`TransientAwsError` (retried), `ParkingError` (`<code>: <detail>`, codes in `ERROR_CODES`),
`GuardRejected` and `LockLost`; retention adds `RetentionRejected`, `RetentionIncomplete` and
`RetentionInvariantError`. Messages carry ids and codes, never payloads or secrets.

The guard accepts exactly `op` (`verify_and_delete` or `verify_only`), `cycle_id`, `role`
and `execution_id`; volume and snapshot ids always come from the cycle record in DynamoDB.

## Environment

`ops`: `INSTANCE_ID`, `PROJECT`, `KMS_KEY_ARN`, `AVAILABILITY_ZONE`, `ROOT_DEVICE_NAME`,
`DATA_DEVICE_NAME`, `ROOT_VOLUME_NAME`, `DATA_VOLUME_NAME`, `ROOT_SIZE_PARAM`,
`DATA_SIZE_PARAM`, `ENABLED_PARAM`, `TABLE_NAME`, `DEFAULT_INIT_RATE`.
`guard`: `INSTANCE_ID`, `PROJECT`, `KMS_KEY_ARN`, `TABLE_NAME`.
`retention`: `INSTANCE_ID`, `PROJECT`, `KMS_KEY_ARN`, `TABLE_NAME`, `KEEP_LAST`, `KEEP_DAILY_DAYS`,
`MAX_DELETES`, `RETENTION_DRY_RUN` (`0` or `1`).

## Local checks

```sh
python3 -m unittest discover -s tests/parking -p '*_test.py' -t .
python3 tests/parking/guard_static_check.py lambda/parking
python3 tests/parking/retention_static_check.py lambda/parking
python3 tests/parking/asl_lint.py modules/parking/state_machine.asl.json
```

The tests need no AWS access and no `boto3`: `tests/parking/fakeaws.py` is an in-memory
account and `tests/parking/sfn_sim.py` interprets the state machine against it.
See [modules/parking/README.md](../../modules/parking/README.md) for the contract.
