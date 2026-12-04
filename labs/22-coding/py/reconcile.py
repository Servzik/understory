"""L9: the reconcile logic of a small controller, as pure functions (standard library only).

A Website {name, namespace, replicas, image} should own a Deployment and a Service, and has an entry in a "registry"
namespace that owner references cannot reach, so a finalizer cleans it up. This is the part an interviewer wants to
see: desired state from spec, a diff against actual state, idempotent actions, status, and deletion. The Go version in
labs/12-controller/controller runs it against a real API server (C21).
"""
FINALIZER = 'handbook.example.com/registry'


def desired(website):
    """Objects the Website should own, keyed by (kind, namespace, name)."""
    name, ns = website['name'], website['namespace']
    labels = {'app.kubernetes.io/name': name}
    owner = {'kind': 'Website', 'name': name, 'controller': True}
    return {
        ('Deployment', ns, name): {'replicas': website.get('replicas', 1), 'image': website.get('image', 'fortio/fortio:1.69.5'),
                                   'labels': labels, 'owner': owner},
        ('Service', ns, name): {'selector': labels, 'port': 8080, 'owner': owner},
        ('ConfigMap', 'registry', '%s-%s' % (ns, name)): {'url': 'http://%s.%s:8080' % (name, ns)},
    }


def plan(website, actual):
    """Actions that move `actual` (dict of key -> object) towards the desired state. Idempotent: no actions when equal.

    Returns a list of (verb, key, object): verbs are add-finalizer, create, update, delete, remove-finalizer.
    Only fields this controller owns are compared, so fields defaulted by the server do not cause updates.
    """
    want = desired(website)
    deleting = website.get('deletionTimestamp') is not None
    finalizers = website.get('finalizers', [])
    actions = []
    if deleting:
        reg = [k for k in want if k[0] == 'ConfigMap']
        for k in reg:
            if k in actual:
                actions.append(('delete', k, None))   # cleanup that garbage collection cannot do
        if FINALIZER in finalizers:
            actions.append(('remove-finalizer', None, None))
        return actions                              # owned Deployment and Service go by garbage collection
    if FINALIZER not in finalizers:
        actions.append(('add-finalizer', None, None))
    for k, obj in want.items():
        have = actual.get(k)
        if have is None:
            actions.append(('create', k, obj))
        elif any(have.get(f) != v for f, v in obj.items()):
            actions.append(('update', k, obj))
    return actions


def status(website, deployment_status):
    """Status the controller writes: readiness from the Deployment, and the generation it acted on."""
    want = website.get('replicas', 1)
    ready = deployment_status.get('readyReplicas', 0)
    caught_up = deployment_status.get('observedGeneration') == deployment_status.get('generation')
    ok = ready == want and caught_up
    return {'readyReplicas': ready, 'observedGeneration': website.get('generation', 1),
            'conditions': [{'type': 'Ready', 'status': 'True' if ok else 'False',
                            'reason': 'AllReplicasReady' if ok else 'Progressing',
                            'message': '%d/%d replicas ready' % (ready, want)}]}


def apply(actions, website, actual):
    """Apply a plan to an in-memory world (for tests and for reasoning about idempotency)."""
    for verb, key, obj in actions:
        if verb == 'add-finalizer':
            website.setdefault('finalizers', []).append(FINALIZER)
        elif verb == 'remove-finalizer':
            website['finalizers'].remove(FINALIZER)
        elif verb in ('create', 'update'):
            actual[key] = dict(actual.get(key, {}), **obj)
        elif verb == 'delete':
            actual.pop(key, None)
