// Go side of bench/http.sh: the same server as bench/c3/httpd.c3, on port 8080 until Ctrl-C or SIGTERM.
// Raw net.Conn and the same parsing, not net/http, so wrk compares the runtimes and not the HTTP stacks.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"syscall"
	"time"
)

const idle = 10 * time.Second

type Item struct {
	Sku   string  `json:"sku"`
	Qty   int     `json:"qty"`
	Price float64 `json:"price"`
}

type Order struct {
	ID       int64 `json:"id"`
	Customer struct {
		Name  string `json:"name"`
		Email string `json:"email"`
	} `json:"customer"`
	Items []Item `json:"items"`
	Note  string `json:"note"`
}

type Reply struct {
	ID    int64   `json:"id"`
	Name  string  `json:"name"`
	Items int     `json:"items"`
	Total float64 `json:"total"`
}

type server struct {
	mu       sync.Mutex
	open     map[net.Conn]bool
	stopping bool
	wg       sync.WaitGroup
}

func (s *server) handle(conn net.Conn) {
	defer s.wg.Done()
	defer conn.Close()
	s.mu.Lock()
	if s.stopping {
		s.mu.Unlock()
		return
	}
	s.open[conn] = true
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.open, conn)
		s.mu.Unlock()
	}()
	in := make([]byte, 8192)
	out := make([]byte, 0, 1024)
	have := 0
	for {
		conn.SetReadDeadline(time.Now().Add(idle))
		s.mu.Lock()
		stopping := s.stopping
		s.mu.Unlock()
		if stopping {
			return
		}
		head := 0
		for head = headerEnd(in[:have]); head == 0; head = headerEnd(in[:have]) {
			if have == len(in) {
				respond(conn, out, "431 Request Header Fields Too Large", "text/plain", nil)
				return
			}
			n, _ := conn.Read(in[have:])
			if n == 0 {
				return
			}
			have += n
		}
		req := in[:head]
		bodyLen, err := contentLength(req)
		if err != nil {
			respond(conn, out, "400 Bad Request", "text/plain", nil)
			return
		}
		total := head + bodyLen
		if total > len(in) {
			respond(conn, out, "413 Content Too Large", "text/plain", nil)
			return
		}
		for have < total {
			n, _ := conn.Read(in[have:])
			if n == 0 {
				return
			}
			have += n
		}
		if route(conn, out, req, in[head:total]) != nil {
			return
		}
		have = copy(in, in[total:have])
	}
}

func route(conn net.Conn, out []byte, req, body []byte) error {
	if bytes.HasPrefix(req, []byte("GET / ")) {
		return respond(conn, out, "200 OK", "text/plain", []byte("Hello, World!"))
	}
	if !bytes.HasPrefix(req, []byte("POST /json ")) {
		return respond(conn, out, "404 Not Found", "text/plain", nil)
	}
	var o Order
	if err := json.Unmarshal(body, &o); err != nil {
		respond(conn, out, "400 Bad Request", "text/plain", nil)
		return err
	}
	r := Reply{ID: o.ID, Name: o.Customer.Name, Items: len(o.Items)}
	for _, it := range o.Items {
		r.Total += float64(it.Qty) * it.Price
	}
	reply, _ := json.Marshal(r)
	return respond(conn, out, "200 OK", "application/json", reply)
}

func headerEnd(buf []byte) int {
	i := bytes.Index(buf, []byte("\r\n\r\n"))
	if i < 0 {
		return 0
	}
	return i + 4
}

func contentLength(req []byte) (int, error) {
	for len(req) > 0 {
		var line []byte
		line, req, _ = bytes.Cut(req, []byte("\r\n"))
		if len(line) < 15 || !bytes.EqualFold(line[:15], []byte("content-length:")) {
			continue
		}
		n, err := strconv.Atoi(string(bytes.TrimSpace(line[15:])))
		if err == nil && n < 0 {
			err = fmt.Errorf("negative length")
		}
		return n, err
	}
	return 0, nil
}

// One write: a separate header and body would wait on the client's delayed ACK.
func respond(conn net.Conn, out []byte, status, typ string, body []byte) error {
	out = fmt.Appendf(out[:0], "HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n\r\n%s",
		status, typ, len(body), body)
	_, err := conn.Write(out)
	return err
}

func main() {
	ln, err := net.Listen("tcp", "127.0.0.1:8080")
	if err != nil {
		panic(err)
	}
	s := &server{open: map[net.Conn]bool{}}
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigs
		s.mu.Lock()
		s.stopping = true
		for c := range s.open {
			c.SetReadDeadline(time.Now())
		}
		s.mu.Unlock()
		ln.Close()
	}()
	for {
		conn, err := ln.Accept()
		if err != nil {
			break
		}
		s.wg.Add(1)
		go s.handle(conn)
	}
	s.wg.Wait()
}
