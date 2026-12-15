//go:build unix

package roosyncmobile

import "syscall"

func raiseFileDescriptorLimit() {
	var rlim syscall.Rlimit
	if syscall.Getrlimit(syscall.RLIMIT_NOFILE, &rlim) != nil {
		return
	}
	target := uint64(4096)
	if rlim.Max < target {
		target = rlim.Max
	}
	if rlim.Cur >= target {
		return
	}
	rlim.Cur = target
	_ = syscall.Setrlimit(syscall.RLIMIT_NOFILE, &rlim)
}
