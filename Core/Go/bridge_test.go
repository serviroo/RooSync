package roosyncmobile

import (
	"strings"
	"testing"
)

func TestIsEphemeralAPIAddress(t *testing.T) {
	for _, address := range []string{"127.0.0.1:0", "[::1]:0"} {
		if !isEphemeralAPIAddress(address) {
			t.Fatalf("%s was not recognized as ephemeral", address)
		}
	}
	for _, address := range []string{"127.0.0.1:8384", "[::1]:8384", "127.0.0.1"} {
		if isEphemeralAPIAddress(address) {
			t.Fatalf("%s was incorrectly recognized as ephemeral", address)
		}
	}
}

func TestAllocateEphemeralAPIAddress(t *testing.T) {
	address, err := allocateEphemeralAPIAddress("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(address, "127.0.0.1:") || strings.HasSuffix(address, ":0") {
		t.Fatalf("unexpected ephemeral address %q", address)
	}
}

func TestClampedMemoryLimitMB(t *testing.T) {
	cases := map[int]int{0: 24, 23: 24, 24: 24, 80: 80, 160: 160, 256: 256, 300: 256}
	for input, expected := range cases {
		if got := clampedMemoryLimitMB(input); got != expected {
			t.Fatalf("clampedMemoryLimitMB(%d) = %d, expected %d", input, got, expected)
		}
	}
}
