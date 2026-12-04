// H3: a minimal Kubernetes device plugin, written for the handbook to show what a GPU device plugin does at its core.
// It is not NVIDIA's plugin. It speaks the kubelet's device plugin API (v1beta1):
//
//  1. serve the DevicePlugin gRPC service on a socket in /var/lib/kubelet/device-plugins/;
//  2. Register with the kubelet (resource name, socket);
//  3. ListAndWatch: stream the device list with health; the kubelet turns it into node capacity and allocatable;
//  4. Allocate: when a container that requests the resource is created, return what the runtime must add to it
//     (environment, mounts, device nodes). That is the moment "nvidia.com/gpu: 1" becomes a device in a container.
//
// With --device-node pointing at a real device (on Docker Desktop with WSL 2: /dev/dxg) and the driver's libraries
// mounted on the node, the allocated container can use the real GPU. Without it, devices are advertised but nothing
// is injected (a simulation). --count N advertises N devices; they all map to the same physical device, which is
// what time-slicing does (H5). A file named unhealthy-<id> in --health-dir marks that device unhealthy.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pb "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

var (
	resource   = flag.String("resource", "nvidia.com/gpu", "extended resource name to advertise")
	count      = flag.Int("count", 1, "number of devices to advertise")
	deviceNode = flag.String("device-node", "/dev/dxg", "device node to inject when it exists on the node")
	probeDev   = flag.String("probe-dev-dir", "/dev", "where the node's /dev is mounted in the plugin's container")
	libRoot    = flag.String("lib-root", "/usr/lib/wsl", "driver library tree to mount read-only into containers")
	healthDir  = flag.String("health-dir", "/var/run/handbook-gpu", "a file unhealthy-<id> here marks a device unhealthy")
	socketName = flag.String("socket", "handbook-gpu.sock", "socket file name under the device plugin directory")
)

const pluginDir = "/var/lib/kubelet/device-plugins/"

type plugin struct {
	pb.UnimplementedDevicePluginServer
	ids       []string
	real      bool
	driverDir string
	mu        sync.Mutex
	health    map[string]string
}

func (p *plugin) devices() []*pb.Device {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := make([]*pb.Device, 0, len(p.ids))
	for _, id := range p.ids {
		out = append(out, &pb.Device{ID: id, Health: p.health[id]})
	}
	return out
}

// refreshHealth reads the health directory and reports whether anything changed.
func (p *plugin) refreshHealth() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	changed := false
	for _, id := range p.ids {
		h := pb.Healthy
		if _, err := os.Stat(filepath.Join(*healthDir, "unhealthy-"+id)); err == nil {
			h = pb.Unhealthy
		}
		if p.health[id] != h {
			log.Printf("health: %s is now %s", id, h)
			p.health[id] = h
			changed = true
		}
	}
	return changed
}

func (p *plugin) GetDevicePluginOptions(context.Context, *pb.Empty) (*pb.DevicePluginOptions, error) {
	return &pb.DevicePluginOptions{}, nil
}

func (p *plugin) ListAndWatch(_ *pb.Empty, s pb.DevicePlugin_ListAndWatchServer) error {
	log.Printf("ListAndWatch: kubelet connected; advertising %d devices", len(p.ids))
	if err := s.Send(&pb.ListAndWatchResponse{Devices: p.devices()}); err != nil {
		return err
	}
	for {
		select {
		case <-s.Context().Done():
			return nil
		case <-time.After(2 * time.Second):
			if p.refreshHealth() {
				if err := s.Send(&pb.ListAndWatchResponse{Devices: p.devices()}); err != nil {
					return err
				}
			}
		}
	}
}

func (p *plugin) Allocate(_ context.Context, req *pb.AllocateRequest) (*pb.AllocateResponse, error) {
	resp := &pb.AllocateResponse{}
	for _, c := range req.ContainerRequests {
		ids := c.DevicesIds
		log.Printf("Allocate: container gets devices %v", ids)
		car := &pb.ContainerAllocateResponse{Envs: map[string]string{"HANDBOOK_GPU_DEVICE_IDS": strings.Join(ids, ",")}}
		if p.real {
			car.Devices = []*pb.DeviceSpec{{ContainerPath: *deviceNode, HostPath: *deviceNode, Permissions: "rw"}}
			car.Mounts = []*pb.Mount{{ContainerPath: *libRoot, HostPath: *libRoot, ReadOnly: true}}
			car.Envs["LD_LIBRARY_PATH"] = p.driverDir
			car.Envs["HANDBOOK_NVIDIA_SMI"] = filepath.Join(p.driverDir, "nvidia-smi")
		}
		resp.ContainerResponses = append(resp.ContainerResponses, car)
	}
	return resp, nil
}

func (p *plugin) PreStartContainer(context.Context, *pb.PreStartContainerRequest) (*pb.PreStartContainerResponse, error) {
	return &pb.PreStartContainerResponse{}, nil
}

func main() {
	flag.Parse()
	host := os.Getenv("NODE_NAME") // set from spec.nodeName in the DaemonSet, so device IDs name the node
	if host == "" {
		host, _ = os.Hostname()
	}
	p := &plugin{health: map[string]string{}}
	for i := 0; i < *count; i++ {
		id := fmt.Sprintf("%s-gpu-%d", host, i)
		p.ids = append(p.ids, id)
		p.health[id] = pb.Healthy
	}
	// On WSL, /usr/lib/wsl/lib holds the loader libcuda.so.1, libnvidia-ml.so.1 and nvidia-smi for the active driver
	// (NVIDIA's CUDA on WSL guide); the driver store under /usr/lib/wsl/drivers may hold older driver versions too.
	libDir := filepath.Join(*libRoot, "lib")
	if _, err := os.Stat(filepath.Join(*probeDev, filepath.Base(*deviceNode))); err == nil {
		if _, err := os.Stat(filepath.Join(libDir, "libcuda.so.1")); err == nil {
			p.real, p.driverDir = true, libDir
		}
	}
	log.Printf("resource %s, %d devices, real device: %v (%s %s)", *resource, *count, p.real, *deviceNode, p.driverDir)
	p.refreshHealth()

	sock := filepath.Join(pluginDir, *socketName)
	_ = os.Remove(sock)
	lis, err := net.Listen("unix", sock)
	if err != nil {
		log.Fatalf("listen: %v", err)
	}
	srv := grpc.NewServer()
	pb.RegisterDevicePluginServer(srv, p)
	go func() { log.Fatal(srv.Serve(lis)) }()

	conn, err := grpc.NewClient("unix://"+pb.KubeletSocket, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		log.Fatalf("dial kubelet: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	_, err = pb.NewRegistrationClient(conn).Register(ctx, &pb.RegisterRequest{
		Version: pb.Version, Endpoint: *socketName, ResourceName: *resource, Options: &pb.DevicePluginOptions{}})
	cancel()
	conn.Close()
	if err != nil {
		log.Fatalf("register: %v", err)
	}
	log.Printf("registered with the kubelet as %s on %s", *resource, sock)

	// The kubelet removes plugin sockets when it restarts; exit so the DaemonSet restarts us and we register again.
	for {
		time.Sleep(2 * time.Second)
		if _, err := os.Stat(sock); err != nil {
			log.Fatalf("socket %s gone (kubelet restarted?): exiting to re-register", sock)
		}
	}
}
