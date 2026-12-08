// Command gotpl runs a go-template on a JSON object, as `kubectl get -o
// go-template=...` does: the object is decoded into plain maps and lists,
// and a missing key prints "<no value>" (kubectl's default,
// --allow-missing-template-keys=true). The render tests use it to run the
// preflight's query (templates/70-preflight.yaml) on crafted requests.
//
//	gotpl -template '<go-template>' < object.json
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"text/template"
)

func main() {
	text := flag.String("template", "", "the go-template")
	flag.Parse()
	var obj any
	if err := json.NewDecoder(os.Stdin).Decode(&obj); err != nil {
		fmt.Fprintln(os.Stderr, "gotpl: the object is not JSON:", err)
		os.Exit(2)
	}
	t, err := template.New("output").Option("missingkey=default").Parse(*text)
	if err != nil {
		fmt.Fprintln(os.Stderr, "gotpl: the template does not parse:", err)
		os.Exit(2)
	}
	if err := t.Execute(os.Stdout, obj); err != nil {
		fmt.Fprintln(os.Stderr, "gotpl:", err)
		os.Exit(1)
	}
}
