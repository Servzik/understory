package main

// L9: unit tests for the reconciler with controller-runtime's fake client: no cluster, no network. They pin down the
// properties an interviewer asks about: owned children, idempotency, drift repair, status, and the finalizer.

import (
	"context"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
)

var req = ctrl.Request{NamespacedName: types.NamespacedName{Namespace: "web", Name: "shop"}}

func setup(t *testing.T) (*Reconciler, client.Client) {
	t.Helper()
	s := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(s); err != nil {
		t.Fatal(err)
	}
	s.AddKnownTypes(GroupVersion, &Website{}, &WebsiteList{})
	metav1.AddToGroupVersion(s, GroupVersion)
	w := &Website{ObjectMeta: metav1.ObjectMeta{Name: "shop", Namespace: "web", Generation: 1},
		Spec: WebsiteSpec{Image: "fortio/fortio:1.69.5", Replicas: 2, Tier: "dev"}}
	c := fake.NewClientBuilder().WithScheme(s).WithObjects(w).
		WithStatusSubresource(&Website{}, &appsv1.Deployment{}).Build()
	return &Reconciler{Client: c, Scheme: s, Identity: "test"}, c
}

func reconcileOK(t *testing.T, r *Reconciler) {
	t.Helper()
	if _, err := r.Reconcile(context.Background(), req); err != nil {
		t.Fatalf("reconcile: %v", err)
	}
}

func TestCreatesOwnedChildrenAndFinalizer(t *testing.T) {
	r, c := setup(t)
	reconcileOK(t, r)
	ctx := context.Background()
	var dep appsv1.Deployment
	if err := c.Get(ctx, req.NamespacedName, &dep); err != nil {
		t.Fatal(err)
	}
	if *dep.Spec.Replicas != 2 || dep.Spec.Template.Spec.Containers[0].Image != "fortio/fortio:1.69.5" {
		t.Fatalf("deployment spec: replicas %d image %s", *dep.Spec.Replicas, dep.Spec.Template.Spec.Containers[0].Image)
	}
	if ref := metav1.GetControllerOf(&dep); ref == nil || ref.Kind != "Website" || ref.Name != "shop" {
		t.Fatalf("deployment owner: %+v", ref)
	}
	var svc corev1.Service
	if err := c.Get(ctx, req.NamespacedName, &svc); err != nil || svc.Spec.Ports[0].Port != 8080 {
		t.Fatalf("service: %v %+v", err, svc.Spec.Ports)
	}
	var cm corev1.ConfigMap
	if err := c.Get(ctx, types.NamespacedName{Namespace: registryNS, Name: "web-shop"}, &cm); err != nil || cm.Data["url"] != "http://shop.web:8080" {
		t.Fatalf("registry entry: %v %v", err, cm.Data)
	}
	var w Website
	_ = c.Get(ctx, req.NamespacedName, &w)
	if !controllerutil.ContainsFinalizer(&w, finalizer) {
		t.Fatal("finalizer not added")
	}
}

func TestIdempotent(t *testing.T) {
	r, c := setup(t)
	reconcileOK(t, r)
	ctx := context.Background()
	var before, after appsv1.Deployment
	_ = c.Get(ctx, req.NamespacedName, &before)
	reconcileOK(t, r)
	_ = c.Get(ctx, req.NamespacedName, &after)
	if before.ResourceVersion != after.ResourceVersion {
		t.Fatalf("second reconcile rewrote the deployment: %s -> %s", before.ResourceVersion, after.ResourceVersion)
	}
}

func TestDriftIsRepaired(t *testing.T) {
	r, c := setup(t)
	reconcileOK(t, r)
	ctx := context.Background()
	var dep appsv1.Deployment
	_ = c.Get(ctx, req.NamespacedName, &dep)
	five := int32(5)
	dep.Spec.Replicas = &five
	if err := c.Update(ctx, &dep); err != nil {
		t.Fatal(err)
	}
	if err := c.Delete(ctx, &corev1.Service{ObjectMeta: metav1.ObjectMeta{Namespace: "web", Name: "shop"}}); err != nil {
		t.Fatal(err)
	}
	reconcileOK(t, r)
	_ = c.Get(ctx, req.NamespacedName, &dep)
	if *dep.Spec.Replicas != 2 {
		t.Fatalf("replicas not repaired: %d", *dep.Spec.Replicas)
	}
	if err := c.Get(ctx, req.NamespacedName, &corev1.Service{}); err != nil {
		t.Fatalf("service not recreated: %v", err)
	}
}

func TestStatusFollowsDeployment(t *testing.T) {
	r, c := setup(t)
	reconcileOK(t, r)
	ctx := context.Background()
	var w Website
	_ = c.Get(ctx, req.NamespacedName, &w)
	if cond := meta.FindStatusCondition(w.Status.Conditions, "Ready"); cond == nil || cond.Status != metav1.ConditionFalse {
		t.Fatalf("expected Ready=False before pods are ready: %+v", cond)
	}
	var dep appsv1.Deployment
	_ = c.Get(ctx, req.NamespacedName, &dep)
	dep.Status.ReadyReplicas = 2
	dep.Status.ObservedGeneration = dep.Generation
	if err := c.Status().Update(ctx, &dep); err != nil {
		t.Fatal(err)
	}
	reconcileOK(t, r)
	_ = c.Get(ctx, req.NamespacedName, &w)
	cond := meta.FindStatusCondition(w.Status.Conditions, "Ready")
	if cond == nil || cond.Status != metav1.ConditionTrue || w.Status.ObservedGeneration != w.Generation || w.Status.ReadyReplicas != 2 {
		t.Fatalf("status after ready: %+v cond %+v", w.Status, cond)
	}
}

func TestDeletionRunsFinalizer(t *testing.T) {
	r, c := setup(t)
	reconcileOK(t, r)
	ctx := context.Background()
	var w Website
	_ = c.Get(ctx, req.NamespacedName, &w)
	if err := c.Delete(ctx, &w); err != nil { // the finalizer keeps it: the fake client sets deletionTimestamp
		t.Fatal(err)
	}
	if err := c.Get(ctx, req.NamespacedName, &w); err != nil || w.DeletionTimestamp.IsZero() {
		t.Fatalf("expected a terminating Website: %v", err)
	}
	reconcileOK(t, r)
	if err := c.Get(ctx, types.NamespacedName{Namespace: registryNS, Name: "web-shop"}, &corev1.ConfigMap{}); !apierrors.IsNotFound(err) {
		t.Fatalf("registry entry still there: %v", err)
	}
	if err := c.Get(ctx, req.NamespacedName, &Website{}); !apierrors.IsNotFound(err) {
		t.Fatalf("Website still there after its finalizer ran: %v", err)
	}
	reconcileOK(t, r) // a reconcile for a deleted object is a no-op
}
