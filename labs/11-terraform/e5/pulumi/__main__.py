"""E5: one ConfigMap, explicitly named so that drift on it can be compared with the other tools."""
import pulumi_kubernetes as k8s

provider = k8s.Provider('kind', kubeconfig=open('/kube/config').read())
k8s.core.v1.ConfigMap('pu-cm', metadata={'name': 'pu-cm', 'namespace': 'drift'}, data={'colour': 'blue'},
                      opts=__import__('pulumi').ResourceOptions(provider=provider))
