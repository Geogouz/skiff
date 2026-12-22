package podhandler

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	kruntime "k8s.io/apimachinery/pkg/runtime"
	apitypes "k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"skifflet/internal/compute"
	"skifflet/internal/compute/endpoint"
)

// The launcher of a pod's sandbox is told how many queues the pod asks for its TAP, in the
// variable that plaid reads in the container; and one that ends without its handshake fails the
// pod at once, however long a sandbox may take to start.
func TestPreparePod_LauncherOfTheSandbox(t *testing.T) {
	for name, annotations := range map[string]map[string]string{"unset": nil, "8": {TapQueuesAnnotation: "8"}} {
		t.Run(name, func(t *testing.T) {
			root, err := os.MkdirTemp("/tmp", "skiff-launcher-")
			if err != nil {
				t.Fatal(err)
			}
			defer os.RemoveAll(root)
			socket := filepath.Join(root, "daemon.sock")
			serveTestReadyNetwork(t, socket, nil)
			launcher, launched := filepath.Join(root, "launcher"), filepath.Join(root, "launched")
			script := "#!/bin/sh\nif [ \"$1\" = pull ]; then echo image > \"$4\"; exit; fi\n" +
				"echo \"${APPTAINERENV_PLAID_TAP_QUEUES-unset}\" > \"$SKIFF_TEST_LAUNCHED\"\nexit 1\n"
			if err := os.WriteFile(launcher, []byte(script), 0755); err != nil {
				t.Fatal(err)
			}
			t.Setenv("SKIFF_TEST_LAUNCHED", launched)
			scheme := kruntime.NewScheme()
			corev1.AddToScheme(scheme)
			oldClient, oldEnvironment, oldSkiff := compute.K8SClient, compute.Environment, compute.Skiff
			compute.K8SClient = fake.NewClientBuilder().WithScheme(scheme).Build()
			compute.Skiff = endpoint.SkiffWithTmp(root, root)
			if err := os.MkdirAll(compute.Skiff.ImageDir(), 0755); err != nil {
				t.Fatal(err)
			}
			compute.Environment.PlaidSocket = socket
			compute.Environment.ApptainerBin = launcher
			compute.Environment.PauseImage = "test/ending-pause:" + name
			defer func() {
				compute.K8SClient, compute.Environment, compute.Skiff = oldClient, oldEnvironment, oldSkiff
			}()

			pod := &corev1.Pod{ObjectMeta: metav1.ObjectMeta{Name: "launcher-" + name, Namespace: "sandbox-start", UID: apitypes.UID("launcher-uid-" + name), Annotations: annotations},
				Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "app", Image: "unused"}}}}
			owner := installOwner(t, pod, nil)
			defer DeletePod(client.ObjectKeyFromObject(pod), pod.DeepCopy())
			select {
			case <-prepare(owner):
			case <-time.After(10 * time.Second):
				t.Fatal("the pod still waits for a launcher that has ended")
			}
			status := owner.GetPod().Status
			if status.Reason != "SandboxReadinessError" || !strings.Contains(status.Message, ErrLauncherEnded.Error()) {
				t.Fatalf("status %s: %s, want SandboxReadinessError: %v", status.Reason, status.Message, ErrLauncherEnded)
			}
			got, err := os.ReadFile(launched)
			if err != nil {
				t.Fatal(err)
			}
			if queues := strings.TrimSpace(string(got)); queues != name {
				t.Fatalf("the launcher was given %q queues, want %q", queues, name)
			}
		})
	}
}
