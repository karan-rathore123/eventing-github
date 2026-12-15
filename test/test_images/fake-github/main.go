/*
Copyright 2026 The Knative Authors

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// fake-github is a minimal stand-in for the GitHub REST API, used by e2e
// tests so a GitHubSource can become Ready without real credentials.
// Point a GitHubSource's spec.githubAPIURL at it. It answers only the
// webhook calls the controller makes through go-github: create, edit and
// delete a repository or organization hook.
package main

import (
	"encoding/json"
	"log"
	"net/http"
	"strconv"
	"sync/atomic"
)

var lastID atomic.Int64

func writeHook(w http.ResponseWriter, status int, id int64) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{"id": id, "active": true})
}

func createHook(w http.ResponseWriter, r *http.Request) {
	id := lastID.Add(1)
	log.Printf("%s %s -> created hook %d", r.Method, r.URL.Path, id)
	writeHook(w, http.StatusCreated, id)
}

func editHook(w http.ResponseWriter, r *http.Request) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		http.Error(w, "invalid hook id", http.StatusBadRequest)
		return
	}
	log.Printf("%s %s -> edited hook %d", r.Method, r.URL.Path, id)
	writeHook(w, http.StatusOK, id)
}

func deleteHook(w http.ResponseWriter, r *http.Request) {
	log.Printf("%s %s -> deleted hook %s", r.Method, r.URL.Path, r.PathValue("id"))
	w.WriteHeader(http.StatusNoContent)
}

func main() {
	mux := http.NewServeMux()
	for _, base := range []string{"/repos/{owner}/{repo}/hooks", "/orgs/{owner}/hooks"} {
		mux.HandleFunc("POST "+base, createHook)
		mux.HandleFunc("PATCH "+base+"/{id}", editHook)
		mux.HandleFunc("DELETE "+base+"/{id}", deleteHook)
	}
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		log.Printf("unhandled %s %s", r.Method, r.URL.Path)
		http.NotFound(w, r)
	})

	log.Println("fake-github listening on :8080")
	log.Fatal(http.ListenAndServe(":8080", mux))
}
