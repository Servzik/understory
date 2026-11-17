// cart: the tiny service the supply-chain lab builds, scans, signs and admits.
package main

import (
	"fmt"
	"log"
	"net/http"
	"os"
)

func main() {
	host, _ := os.Hostname()
	http.HandleFunc("/readyz", func(w http.ResponseWriter, r *http.Request) { fmt.Fprintln(w, "ok") })
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "cart %s on %s\n", version, host)
	})
	log.Printf("cart %s listening on :8080", version)
	log.Fatal(http.ListenAndServe(":8080", nil))
}

var version = "1.0.0"
