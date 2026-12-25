// Local-only deterministic fixture server for Tools/demo_load.sh.
package main

import (
	"encoding/binary"
	"fmt"
	"io/ioutil"
	"net"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

const page = 100000

var ready int32
var updates [2][]byte
var lock sync.Mutex

func serve(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	if r.URL.Path == "/ready" && r.Method == "POST" {
		bit := int32(1)
		if q.Get("device") == "B" {
			bit = 2
		}
		data, err := ioutil.ReadAll(http.MaxBytesReader(w, r.Body, 1000000))
		if err != nil || len(data) != 1000000 {
			w.WriteHeader(400)
			return
		}
		lock.Lock()
		if updates[bit-1] == nil {
			updates[bit-1] = data
		}
		lock.Unlock()
		for {
			old := atomic.LoadInt32(&ready)
			if atomic.CompareAndSwapInt32(&ready, old, old|bit) {
				break
			}
		}
		w.WriteHeader(204)
		return
	}
	sync := r.URL.Path == "/sync"
	n, err := strconv.Atoi(q.Get("page"))
	if err != nil || n < 0 || n >= 2000 || (sync && n >= 20) || (!sync && r.URL.Path != "/fetch") {
		http.NotFound(w, r)
		return
	}
	if sync && atomic.LoadInt32(&ready) != 3 {
		w.WriteHeader(425)
		return
	}
	time.Sleep(time.Millisecond * time.Duration(1+n%4))
	if q.Get("attempt") == "0" {
		if n%101 == 3 {
			w.Header().Set("Retry-After", "0")
			w.WriteHeader(429)
			return
		}
		if n%103 == 7 {
			w.WriteHeader(503)
			return
		}
	}
	data := make([]byte, page*24)
	for i := 0; i < page; i++ {
		id := n*page + i
		if sync {
			id = id*100 + id%10
		}
		room := id / 100
		members := 8
		if room%5 == 0 {
			members = 2
		}
		kind := id % 10
		reader := room*8 + (id+1)%members
		if kind == 9 {
			reader = -1
		}
		target := -1
		if kind == 1 || kind == 8 {
			target = id - kind
		}
		version := 0
		if sync {
			version = int(updates[room%2][room/2])
		}
		row := data[i*24:]
		binary.LittleEndian.PutUint32(row, uint32(id))
		binary.LittleEndian.PutUint32(row[4:], uint32(room*8+id%members))
		binary.LittleEndian.PutUint32(row[8:], uint32(reader))
		binary.LittleEndian.PutUint32(row[12:], uint32(target))
		binary.LittleEndian.PutUint32(row[16:], uint32(version*256+kind))
		// Four synthetic payload bytes per record, never actual user media.
		binary.LittleEndian.PutUint32(row[20:], uint32(id*31+version))
	}
	if q.Get("attempt") == "0" {
		if n%107 == 11 {
			data = data[:len(data)-24]
		}
		if n%109 == 13 {
			copy(data[24:48], data[:24])
		}
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Cache-Control", "no-store")
	w.Write(data)
}

func main() {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	fmt.Println(listener.Addr().(*net.TCPAddr).Port)
	server := http.Server{Handler: http.HandlerFunc(serve), ReadHeaderTimeout: 5 * time.Second, WriteTimeout: 15 * time.Second}
	panic(server.Serve(listener))
}
