//go:build linux

package gateway

import (
	"encoding/binary"
	"net"
	"os"
	"os/exec"
	"testing"
	"time"

	"plaid/pkg/packet"
	"plaid/pkg/tap"
)

// slirp4netns, the uplink's other end, asks for a pod's address with ARP whenever it has
// forgotten it, and waits only a second for the answer: the kernel gives it at once, without
// the random delay of up to 0.8 s that it has for the answers of a proxy.
func TestUplinkAnswersForThePodsAtOnce(t *testing.T) {
	const inside = "PLAID_GATEWAY_TEST_NAMESPACE"
	if os.Getenv(inside) == "" {
		if err := exec.Command("unshare", "-Urn", "true").Run(); err != nil {
			t.Skipf("cannot create a user and network namespace here: %v", err)
		}
		cmd := exec.Command("unshare", "-Urn", os.Args[0], "-test.run=^"+t.Name()+"$", "-test.v")
		cmd.Env = append(os.Environ(), inside+"=1")
		out, err := cmd.CombinedOutput()
		t.Logf("%s", out)
		if err != nil {
			t.Fatalf("the namespace child failed: %v", err)
		}
		return
	}

	cidr := func(s string) *net.IPNet {
		_, network, err := net.ParseCIDR(s)
		if err != nil {
			t.Fatal(err)
		}
		return network
	}
	guest := net.ParseIP("10.0.2.100")
	uplink, err := tap.CreateAndConfigureTap(tap.TapConfig{Name: "tap0", IP: guest, Mask: net.CIDRMask(24, 32), MTU: 1500})
	if err != nil {
		t.Fatal(err)
	}
	a, err := Start(Config{Uplink: "tap0", GuestAddress: guest, GatewayIP: net.ParseIP("10.244.1.1"), GatewayMAC: net.HardwareAddr{2, 0, 0, 0, 0, 2},
		NodeCIDR: cidr("10.244.1.0/24"), ClusterCIDR: cidr("10.244.0.0/16"), ServiceCIDR: cidr("10.96.0.0/12"), MTU: 1450})
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()

	// The addresses that the kernel answers for, as they come out at the uplink's other end
	answers := make(chan string, 64)
	go func() {
		buf := make([]byte, 2048)
		for {
			n, err := uplink.Read(buf)
			if err != nil {
				return
			}
			if frame := buf[min(packet.VnetHeaderLen, n):n]; len(frame) >= 42 && binary.BigEndian.Uint16(frame[12:]) == 0x0806 && frame[21] == 2 {
				answers <- net.IP(frame[28:32]).String()
			}
		}
	}()
	const questions = 20
	begun := time.Now()
	for i := byte(0); i < questions; i++ {
		pod := net.IPv4(10, 244, 1, 4+i).To4()
		frame := make([]byte, packet.VnetHeaderLen+60)
		eth := frame[packet.VnetHeaderLen:]
		copy(eth, []byte{0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x52, 0x55, 10, 0, 2, 2, 0x08, 0x06}) // from slirp4netns to all
		copy(eth[14:], []byte{0, 1, 8, 0, 6, 4, 0, 1, 0x52, 0x55, 10, 0, 2, 2, 10, 0, 2, 2})       // who has
		copy(eth[38:], pod)
		if _, err := uplink.Write(frame); err != nil {
			t.Fatal(err)
		}
		select {
		case got := <-answers:
			if got != pod.String() {
				t.Fatalf("an answer for %s to the question for %s", got, pod)
			}
		case <-time.After(5 * time.Second):
			t.Fatalf("no answer for %s", pod)
		}
	}
	// With the delay, each waits 0.4 s on average.
	if took := time.Since(begun); took > questions*100*time.Millisecond {
		t.Fatalf("%d questions, one after the other, took %s", questions, took)
	}
}
