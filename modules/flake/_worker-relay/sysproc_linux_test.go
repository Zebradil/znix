package main

import (
	"crypto/tls"
	"net"
	"syscall"
	"testing"
	"time"
)

func userTimeoutOf(t *testing.T, c net.Conn) time.Duration {
	t.Helper()
	rc, err := c.(*tls.Conn).NetConn().(*net.TCPConn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var ms int
	if cerr := rc.Control(func(fd uintptr) {
		ms, err = syscall.GetsockoptInt(int(fd), syscall.IPPROTO_TCP, tcpUserTimeoutOpt)
	}); cerr != nil || err != nil {
		t.Fatal(cerr, err)
	}
	return time.Duration(ms) * time.Millisecond
}

// Both ends of the agent connection fail writes the peer stops acknowledging.
func TestTCPUserTimeout(t *testing.T) {
	cert, pin, err := selfSigned()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := listen("127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &tls.Config{MinVersion: tls.VersionTLS13, Certificates: []tls.Certificate{cert}}
	type result struct {
		c   net.Conn
		err error
	}
	accepted := make(chan result, 1)
	go func() {
		c, err := acceptAgent(ln, srv, "tok", time.Now().Add(10*time.Second), func() net.IP { return nil })
		accepted <- result{c, err}
	}()
	agent, err := dialPinned(ln.Addr().String(), pin, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer agent.Close()
	if err := writeFrame(agent, msgHello, []byte("tok")); err != nil {
		t.Fatal(err)
	}
	r := <-accepted
	if r.err != nil {
		t.Fatal(r.err)
	}
	defer r.c.Close()
	if a, s := userTimeoutOf(t, agent), userTimeoutOf(t, r.c); a != userTimeout || s != userTimeout {
		t.Errorf("TCP_USER_TIMEOUT agent %s, relay %s, want %s", a, s, userTimeout)
	}
}
