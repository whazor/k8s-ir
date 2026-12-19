// Both clusters use this probe. Throughput batches open fresh connections.
// Fixed-rate resource windows allow HTTP keep-alive.
package main

import (
	"context"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"runtime"
	"sort"
	"sync/atomic"
	"time"
)

// Each Pod runs one phase. Bind distinct ports below Linux's ephemeral
// range so fresh connections never reuse a tuple from an earlier request.
var port atomic.Int32

func dial(ctx context.Context, network, addr string) (net.Conn, error) {
	local := &net.TCPAddr{Port: 10000 + int(port.Add(1))}
	d := net.Dialer{LocalAddr: local}
	return d.DialContext(ctx, "tcp4", addr)
}

type batch struct {
	URL    string
	N      int
	Status int
	RPS    int
}

func measure(b batch) map[string]any {
	client := http.Client{Timeout: 2 * time.Second, Transport: &http.Transport{DisableKeepAlives: b.RPS == 0, DialContext: dial},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	if b.N == 1 {
		client.Timeout = 750 * time.Millisecond
	}
	samples := make([]int64, b.N)
	timeouts := 0
	start := time.Now()
	for i := range samples {
		if b.RPS > 0 {
			// Schedule against a fixed clock so response time does not change the offered load.
			time.Sleep(time.Until(start.Add(time.Duration(i) * time.Second / time.Duration(b.RPS))))
		}
		t := time.Now()
		resp, err := client.Get(b.URL)
		if err != nil {
			if b.Status == 0 {
				return map[string]any{"blocked": err.Error()}
			}
			// A timed-out request consumes its full wall time. Never retry
			// it or count it towards delivered requests per second.
			if b.N > 1 && os.IsTimeout(err) && timeouts < 10 {
				timeouts++
				samples[i] = time.Since(t).Nanoseconds()
				continue
			}
			return map[string]any{"error": err.Error()}
		}
		body, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil || resp.StatusCode != b.Status || (b.Status == 200 && string(body) != "echo") {
			return map[string]any{"error": resp.Status, "body": string(body)}
		}
		samples[i] = time.Since(t).Nanoseconds()
	}
	elapsed := time.Since(start)
	sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
	return map[string]any{"n": b.N, "timeouts": timeouts, "seconds": elapsed.Seconds(), "rps": float64(b.N-timeouts) / elapsed.Seconds(),
		"p50_us": float64(samples[b.N/2]) / 1000, "p95_us": float64(samples[(95*b.N-1)/100]) / 1000}
}

func main() {
	runtime.GOMAXPROCS(1)
	if os.Args[1] == "echo" {
		handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "echo") })
		go func() { log.Fatal(http.ListenAndServe("0.0.0.0:8081", handler)) }()
		log.Fatal(http.ListenAndServe("0.0.0.0:8080", handler))
	}
	in, err := os.Open("/exchange/requests")
	if err != nil {
		log.Fatal(err)
	}
	out, err := os.OpenFile("/exchange/replies", os.O_WRONLY, 0)
	if err != nil {
		log.Fatal(err)
	}
	decoder, encoder := json.NewDecoder(in), json.NewEncoder(out)
	for {
		var b batch
		if err := decoder.Decode(&b); err != nil {
			log.Fatal(err)
		}
		if err := encoder.Encode(measure(b)); err != nil {
			log.Fatal(err)
		}
	}
}
