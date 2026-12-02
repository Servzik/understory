# Conftest policy (Rego v1): no workload may mount a hostPath volume.
# Unlike Checkov, Rego sees the raw YAML, so the rule must find the pod spec itself:
# a Pod keeps it at spec, a Deployment/StatefulSet/DaemonSet/Job at spec.template.spec,
# a CronJob at spec.jobTemplate.spec.template.spec.
package main

import rego.v1

pod_spec := input.spec if input.kind == "Pod"

pod_spec := input.spec.template.spec if input.kind in {"Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job"}

pod_spec := input.spec.jobTemplate.spec.template.spec if input.kind == "CronJob"

deny contains msg if {
	some v in pod_spec.volumes
	v.hostPath
	msg := sprintf("%s/%s mounts hostPath %q (volume %q)", [input.kind, input.metadata.name, v.hostPath.path, v.name])
}
