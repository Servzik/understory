# Unit tests for workloads.rego: run with `conftest verify -p f2/rego`.
package main

import rego.v1

deployment(vols) := {"kind": "Deployment", "metadata": {"name": "d"}, "spec": {"template": {"spec": {"volumes": vols}}}}

cronjob(vols) := {"kind": "CronJob", "metadata": {"name": "c"}, "spec": {"jobTemplate": {"spec": {"template": {"spec": {"volumes": vols}}}}}}

test_deployment_hostpath_denied if {
	count(deny) == 1 with input as deployment([{"name": "h", "hostPath": {"path": "/"}}])
}

test_cronjob_hostpath_denied if {
	count(deny) == 1 with input as cronjob([{"name": "h", "hostPath": {"path": "/var/run"}}])
}

test_emptydir_allowed if {
	count(deny) == 0 with input as deployment([{"name": "e", "emptyDir": {}}])
}

test_no_volumes_allowed if {
	count(deny) == 0 with input as {"kind": "Pod", "metadata": {"name": "p"}, "spec": {}}
}

test_unknown_kind_is_ignored if {
	# A kind the rule does not know is silently allowed: the test documents that gap.
	count(deny) == 0 with input as {"kind": "Rollout", "metadata": {"name": "r"}, "spec": {"template": {"spec": {"volumes": [{"name": "h", "hostPath": {"path": "/"}}]}}}}
}
