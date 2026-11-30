package mobile

import (
	"bufio"
	"bytes"
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/transport/socks5"
	N "github.com/metacubex/sing/common/network"
)

type sharingConfiguration struct {
	Enabled       bool   `json:"enabled"`
	ListenAddress string `json:"listenAddress"`
	HTTPPort      int    `json:"httpPort"`
	SOCKSPort     int    `json:"socksPort"`
	Username      string `json:"username"`
	Password      string `json:"password"`
}

type sharingStatus struct {
	Enabled       bool   `json:"enabled"`
	ListenAddress string `json:"listenAddress"`
	HTTPPort      int    `json:"httpPort"`
	SOCKSPort     int    `json:"socksPort"`
}

type sharingServer struct {
	basicToken  []byte
	session     *Session
	config      sharingConfiguration
	ctx         context.Context
	cancel      context.CancelFunc
	listeners   []net.Listener
	mu          sync.Mutex
	closed      bool
	connections map[net.Conn]struct{}
	tasks       sync.WaitGroup
}

func (s *Session) ConfigureSharing(configJSON string) (string, error) {
	if len(configJSON) > 4096 {
		return "", errors.New("sharing configuration is too large")
	}
	var config sharingConfiguration
	decoder := json.NewDecoder(strings.NewReader(configJSON))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&config); err != nil {
		return "", errors.New("invalid sharing configuration")
	}
	if decoder.Decode(new(any)) != io.EOF {
		return "", errors.New("invalid sharing configuration")
	}
	if config.Enabled {
		address, err := netip.ParseAddr(config.ListenAddress)
		address = address.Unmap()
		if err != nil || address.Zone() != "" || !(address.IsUnspecified() || address.IsLoopback() || address.IsPrivate() || address.Is4() && address.IsLinkLocalUnicast()) {
			return "", errors.New("listenAddress must be a local network, loopback or unspecified address")
		}
		if config.HTTPPort < 1 || config.HTTPPort > 65535 || config.SOCKSPort < 1 || config.SOCKSPort > 65535 || config.HTTPPort == config.SOCKSPort {
			return "", errors.New("HTTP and SOCKS ports must be different values from 1 to 65535")
		}
		if strings.TrimSpace(config.Username) == "" || config.Password == "" || len(config.Username) > 255 || len(config.Password) > 255 || strings.Contains(config.Username, ":") {
			return "", errors.New("sharing requires a username and password of at most 255 bytes")
		}
	}
	s.sharingMu.Lock()
	defer s.sharingMu.Unlock()
	s.mu.Lock()
	closed := s.closed
	s.mu.Unlock()
	if closed {
		return "", errors.New("session is closed")
	}
	s.stopSharingLocked()
	if !config.Enabled {
		return s.sharingStatusLocked()
	}
	server := &sharingServer{session: s, config: config, connections: make(map[net.Conn]struct{})}
	server.basicToken = []byte(base64.StdEncoding.EncodeToString([]byte(config.Username + ":" + config.Password)))
	server.ctx, server.cancel = context.WithCancel(s.ctx)
	for _, port := range []int{config.HTTPPort, config.SOCKSPort} {
		listener, err := net.Listen("tcp", net.JoinHostPort(config.ListenAddress, strconv.Itoa(port)))
		if err != nil {
			server.close()
			return "", errors.New("could not bind sharing listener; verify address and port availability")
		}
		server.listeners = append(server.listeners, &sharingListener{Listener: listener, server: server})
	}
	s.sharing = server
	server.tasks.Go(func() { server.serveHTTP(server.listeners[0]) })
	server.tasks.Go(func() { server.acceptSOCKS(server.listeners[1]) })
	s.telemetry.addLog("info", "Authenticated HTTP and SOCKS5 TCP sharing enabled")
	return s.sharingStatusLocked()
}

func (s *Session) SharingStatusJSON() (string, error) {
	s.sharingMu.Lock()
	defer s.sharingMu.Unlock()
	return s.sharingStatusLocked()
}
func (s *Session) sharingStatusLocked() (string, error) {
	status := sharingStatus{}
	if s.sharing != nil {
		c := s.sharing.config
		status = sharingStatus{true, c.ListenAddress, c.HTTPPort, c.SOCKSPort}
	}
	data, err := json.Marshal(status)
	return string(data), err
}
func (s *Session) stopSharingLocked() {
	if s.sharing != nil {
		s.sharing.close()
		s.sharing = nil
		s.telemetry.addLog("info", "Proxy sharing stopped")
	}
}

// Both protocols share the same connection limit and shutdown accounting.
type sharingListener struct {
	net.Listener
	server *sharingServer
}

func (l *sharingListener) Accept() (net.Conn, error) {
	s := l.server
	for {
		conn, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		s.mu.Lock()
		if !s.closed && len(s.connections) < 128 {
			s.connections[conn] = struct{}{}
			s.tasks.Add(1)
			s.mu.Unlock()
			return &sharingConn{Conn: conn, server: s}, nil
		}
		s.mu.Unlock()
		conn.Close()
	}
}

// Account for ordinary HTTP, hijacked connections and SOCKS with the same
// owner. Shutdown closes the underlying sockets, then waits for their owners.
type sharingConn struct {
	net.Conn
	server *sharingServer
	once   sync.Once
}

func (c *sharingConn) CloseWrite() error { return N.CloseWrite(c.Conn) }

func (c *sharingConn) Close() error {
	err := c.Conn.Close()
	c.once.Do(func() {
		c.server.mu.Lock()
		delete(c.server.connections, c.Conn)
		c.server.mu.Unlock()
		c.server.tasks.Done()
	})
	return err
}

func (s *sharingServer) acceptSOCKS(listener net.Listener) {
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		go func() {
			defer conn.Close()
			_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
			s.serveSOCKS(conn)
		}()
	}
}

func (s *sharingServer) close() {
	s.mu.Lock()
	s.closed = true
	connections := make([]net.Conn, 0, len(s.connections))
	for conn := range s.connections {
		connections = append(connections, conn)
	}
	s.mu.Unlock()
	s.cancel()
	for _, l := range s.listeners {
		_ = l.Close()
	}
	for _, c := range connections {
		_ = c.Close()
	}
	s.tasks.Wait()
}

type sharingClientKey struct{}

func (s *sharingServer) serveHTTP(listener net.Listener) {
	transport := &http.Transport{
		DialContext: s.httpDial, DisableKeepAlives: true, DisableCompression: true,
		ResponseHeaderTimeout: 60 * time.Second, TLSHandshakeTimeout: 10 * time.Second,
		ExpectContinueTimeout: time.Second,
	}
	defer transport.CloseIdleConnections()
	proxy := &httputil.ReverseProxy{
		// Preserve the absolute request URL. ReverseProxy strips hop-by-hop
		// headers (including Proxy-Authorization) before calling Rewrite.
		Rewrite: func(*httputil.ProxyRequest) {}, Transport: transport,
	}
	server := &http.Server{
		ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 10 * time.Second, MaxHeaderBytes: 64 << 10,
		DisableGeneralOptionsHandler: true,
		BaseContext:                  func(net.Listener) context.Context { return s.ctx },
		ConnContext: func(ctx context.Context, conn net.Conn) context.Context {
			return context.WithValue(ctx, sharingClientKey{}, conn)
		},
		Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			s.tasks.Add(1)
			defer s.tasks.Done()
			scheme, token, _ := strings.Cut(req.Header.Get("Proxy-Authorization"), " ")
			if !strings.EqualFold(scheme, "Basic") || subtle.ConstantTimeCompare([]byte(token), s.basicToken) != 1 {
				w.Header().Set("Proxy-Authenticate", `Basic realm="Proxy"`)
				http.Error(w, "Proxy authentication required", http.StatusProxyAuthRequired)
				return
			}
			if req.Method == http.MethodConnect {
				s.serveConnect(w, req)
				return
			}
			if (req.URL.Scheme != "http" && req.URL.Scheme != "https") || req.URL.Hostname() == "" {
				http.Error(w, "Absolute HTTP or HTTPS URL required", http.StatusBadRequest)
				return
			}
			proxy.ServeHTTP(w, req)
		}),
	}
	_ = server.Serve(listener)
}

func (s *sharingServer) httpDial(ctx context.Context, _, address string) (net.Conn, error) {
	target := socks5.ParseAddr(address)
	if target == nil {
		return nil, socks5.ErrAddressNotSupported
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, net.ErrClosed
	}
	s.tasks.Add(1)
	s.mu.Unlock()
	client := ctx.Value(sharingClientKey{}).(net.Conn)
	left, right := net.Pipe()
	conn, metadata := inbound.NewHTTP(target, client, right, inbound.WithInName("IOS-SHARING"))
	go func() {
		defer s.tasks.Done()
		_ = s.session.forwardTCP(s.ctx, conn, metadata, s, nil)
	}()
	return left, nil
}

// Preserve tunnel bytes already buffered by net/http with the CONNECT headers.
type sharingBufferedConn struct {
	net.Conn
	reader *bufio.Reader
}

func (c *sharingBufferedConn) CloseWrite() error          { return N.CloseWrite(c.Conn) }
func (c *sharingBufferedConn) Read(p []byte) (int, error) { return c.reader.Read(p) }

func (s *sharingServer) serveConnect(w http.ResponseWriter, req *http.Request) {
	target := socks5.ParseAddr(req.Host)
	if target == nil {
		http.Error(w, "Invalid CONNECT destination", http.StatusBadRequest)
		return
	}
	client, buffered, err := http.NewResponseController(w).Hijack()
	if err != nil {
		return
	}
	conn, metadata := inbound.NewSocket(target, client, C.HTTPS, inbound.WithInName("IOS-SHARING"))
	_ = s.session.forwardTCP(s.ctx, &sharingBufferedConn{conn, buffered.Reader}, metadata, s, func(dialErr error) error {
		if dialErr != nil {
			_, _ = io.WriteString(client, "HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
			return dialErr
		}
		_, err := io.WriteString(client, "HTTP/1.1 200 Connection established\r\n\r\n")
		return err
	})
}

func (s *sharingServer) serveSOCKS(conn net.Conn) {
	if err := s.authenticateSOCKS(conn); err != nil {
		return
	}
	var header [3]byte
	if _, err := io.ReadFull(conn, header[:]); err != nil {
		return
	}
	if header[0] != 5 || header[2] != 0 {
		return
	}
	if header[1] != socks5.CmdConnect {
		_, _ = conn.Write([]byte{5, 7, 0, 1, 0, 0, 0, 0, 0, 0})
		return
	}
	address, err := socks5.ReadAddr(conn, make([]byte, socks5.MaxAddrLen))
	if err != nil {
		_, _ = conn.Write([]byte{5, 8, 0, 1, 0, 0, 0, 0, 0, 0})
		return
	}
	inboundConn, metadata := inbound.NewSocket(address, conn, C.SOCKS5, inbound.WithInName("IOS-SHARING"))
	_ = s.session.forwardTCP(s.ctx, inboundConn, metadata, s, func(dialError error) error {
		if dialError != nil {
			_, _ = conn.Write([]byte{5, 1, 0, 1, 0, 0, 0, 0, 0, 0})
			return dialError
		}
		_, err := conn.Write([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0})
		if err != nil {
			return err
		}
		return conn.SetDeadline(time.Time{})
	})
}

func (s *sharingServer) authenticateSOCKS(conn net.Conn) error {
	var header [2]byte
	if _, err := io.ReadFull(conn, header[:]); err != nil {
		return err
	}
	if header[0] != 5 || header[1] == 0 {
		return errors.New("invalid SOCKS greeting")
	}
	methods := make([]byte, int(header[1]))
	if _, err := io.ReadFull(conn, methods); err != nil {
		return err
	}
	if !bytes.Contains(methods, []byte{2}) {
		_, _ = conn.Write([]byte{5, 255})
		return errors.New("SOCKS authentication required")
	}
	if _, err := conn.Write([]byte{5, 2}); err != nil {
		return err
	}
	if _, err := io.ReadFull(conn, header[:]); err != nil {
		return err
	}
	if header[0] != 1 || header[1] == 0 {
		return errors.New("invalid SOCKS authentication")
	}
	username := make([]byte, int(header[1]))
	if _, err := io.ReadFull(conn, username); err != nil {
		return err
	}
	var size [1]byte
	if _, err := io.ReadFull(conn, size[:]); err != nil {
		return err
	}
	password := make([]byte, int(size[0]))
	if _, err := io.ReadFull(conn, password); err != nil {
		return err
	}
	if subtle.ConstantTimeCompare(username, []byte(s.config.Username)) != 1 || subtle.ConstantTimeCompare(password, []byte(s.config.Password)) != 1 {
		_, _ = conn.Write([]byte{1, 1})
		s.session.telemetry.addLog("warning", "SOCKS sharing authentication failed")
		return errors.New("authentication failed")
	}
	_, err := conn.Write([]byte{1, 0})
	return err
}

func (s *sharingServer) checkTarget(target *C.Metadata) error {
	host := strings.ToLower(strings.TrimRight(target.Host, "."))
	if host == "localhost" || strings.HasSuffix(host, ".localhost") {
		return errors.New("local sharing destination is forbidden")
	}
	if literal, err := netip.ParseAddr(host); err == nil {
		if err := s.checkIP(literal, target.DstPort); err != nil {
			return err
		}
	}
	return s.checkIP(target.DstIP, target.DstPort)
}

func (s *sharingServer) checkIP(address netip.Addr, port uint16) error {
	ip := address.Unmap().WithZone("")
	if !ip.IsValid() {
		return nil
	}
	if ip.IsLoopback() || ip.IsUnspecified() || ip.IsMulticast() || ip.IsLinkLocalUnicast() {
		return errors.New("local sharing destination is forbidden")
	}
	if int(port) != s.config.HTTPPort && int(port) != s.config.SOCKSPort {
		return nil
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return err
	}
	for _, addr := range addrs {
		if network, ok := addr.(*net.IPNet); ok {
			local, _ := netip.AddrFromSlice(network.IP)
			if local.Unmap() == ip {
				return errors.New("sharing listener cannot connect to itself")
			}
		}
	}
	return nil
}

// Pin the checked address on locally resolved routes. Keeping Host on a DIRECT
// dial would let the adapter resolve it a second time after this check.
func (s *sharingServer) dialTarget(ctx context.Context, target *C.Metadata, proxy C.Proxy) (*C.Metadata, error) {
	if err := s.checkTarget(target); err != nil {
		return nil, err
	}
	pinned := target.Clone()
	if err := resolveL3Destination(ctx, pinned, proxy); err != nil {
		return nil, err
	}
	if err := s.checkTarget(pinned); err != nil {
		return nil, err
	}
	// The direct dialer consults hosts even for numeric literals. A hosts
	// entry may supply several addresses for that literal; check each one.
	if proxy.Type() == C.Direct || proxy.Type() == C.Compatible {
		if hosts, ok := resolver.DefaultHosts.Search(pinned.DstIP.String(), false); ok {
			for _, ip := range hosts.IPs {
				if err := s.checkIP(ip, pinned.DstPort); err != nil {
					return nil, err
				}
			}
		}
	}
	return pinned, nil
}
