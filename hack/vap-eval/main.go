// Command vap-eval runs the chart's ValidatingAdmissionPolicies on a table of
// admission requests, offline, with the Kubernetes API server's own CEL
// compiler and validator (k8s.io/apiserver). hack/chart-render-tests.sh uses
// it, so a wrong expression fails in CI and not only on a cluster.
//
//	vap-eval -policies <rendered chart> -cases <cases file> -to <Template Operator's user name>
//
// For each case, every policy whose match constraints select the request is
// run, as the API server runs it: match conditions, variables, validations and
// message expressions, with the policy's failure policy. A policy refuses only
// when a binding to it has the Deny action. The output is one line per case,
// PASS or FAIL; the exit code is 1 when a case fails, 2 on a bad input.
//
// Not modelled (the chart uses none; a policy or binding that uses one is an
// input error): paramKind, objectSelector, excludeResourceRules,
// matchPolicy Exact, and a binding's matchResources or paramRef.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"slices"
	"strings"

	v1 "k8s.io/api/admissionregistration/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"k8s.io/apiserver/pkg/admission"
	"k8s.io/apiserver/pkg/admission/plugin/cel"
	"k8s.io/apiserver/pkg/admission/plugin/policy/validating"
	"k8s.io/apiserver/pkg/admission/plugin/webhook/matchconditions"
	celconfig "k8s.io/apiserver/pkg/apis/cel"
	"k8s.io/apiserver/pkg/authentication/user"
	"k8s.io/apiserver/pkg/authorization/authorizer"
	"k8s.io/apiserver/pkg/cel/environment"
	"sigs.k8s.io/yaml"
)

// testCase is one admission request and the outcome it must have.
type testCase struct {
	Name      string `json:"name"`
	User      string `json:"user"`
	Operation string `json:"operation"`
	Namespace string `json:"namespace"`
	// NamespaceLabels are the labels of the request's namespace, besides
	// kubernetes.io/metadata.name (for a policy's namespaceSelector).
	NamespaceLabels map[string]string `json:"namespaceLabels"`
	Resource        string            `json:"resource"`
	Object          map[string]any    `json:"object"`
	OldObject       map[string]any    `json:"oldObject"`
	// Allow lists what the authorizer grants the user, as
	// "<verb> <group>/<resource>[/<subresource>]"; everything else is denied.
	Allow   []string `json:"allow"`
	Want    string   `json:"want"`    // allowed or refused
	Message string   `json:"message"` // a refusal's message contains it
}

type casesFile struct {
	// Users maps a name used in cases to a user name; "template-operator"
	// is always the -to user.
	Users map[string]string `json:"users"`
	Cases []testCase        `json:"cases"`
}

type policy struct {
	vap       *v1.ValidatingAdmissionPolicy
	validator validating.Validator
	deny      bool
}

func main() {
	policiesFile := flag.String("policies", "", "a multi-document YAML file with the policies and their bindings")
	casesPath := flag.String("cases", "", "the cases file")
	to := flag.String("to", "", "Template Operator's user name (system:serviceaccount:<ns>:<name>)")
	flag.Parse()
	if *policiesFile == "" || *casesPath == "" || *to == "" {
		fmt.Fprintln(os.Stderr, "usage: vap-eval -policies <file> -cases <file> -to <user>")
		os.Exit(2)
	}
	policies, err := loadPolicies(*policiesFile)
	if err != nil {
		fmt.Fprintln(os.Stderr, "vap-eval:", err)
		os.Exit(2)
	}
	raw, err := os.ReadFile(*casesPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "vap-eval:", err)
		os.Exit(2)
	}
	var cf casesFile
	if err := yaml.UnmarshalStrict(raw, &cf); err != nil {
		fmt.Fprintln(os.Stderr, "vap-eval: cases:", err)
		os.Exit(2)
	}
	if cf.Users == nil {
		cf.Users = map[string]string{}
	}
	cf.Users["template-operator"] = *to
	failed := 0
	for i, c := range cf.Cases {
		got, msg, err := run(policies, cf.Users, c)
		switch {
		case err != nil:
			fmt.Fprintf(os.Stderr, "vap-eval: case %d (%s): %v\n", i+1, c.Name, err)
			os.Exit(2)
		case got != c.Want:
			failed++
			fmt.Printf("FAIL %s: %s, want %s (%s)\n", c.Name, got, c.Want, msg)
		case got == "refused" && !strings.Contains(msg, c.Message):
			failed++
			fmt.Printf("FAIL %s: refused with [%s], want a message with [%s]\n", c.Name, msg, c.Message)
		default:
			fmt.Printf("PASS %s\n", c.Name)
		}
	}
	if failed > 0 {
		os.Exit(1)
	}
}

func loadPolicies(path string) ([]*policy, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	dec := utilyaml.NewYAMLOrJSONDecoder(f, 4096)
	byName := map[string]*policy{}
	var order []string
	var bindings []*v1.ValidatingAdmissionPolicyBinding
	for {
		var u unstructured.Unstructured
		if err := dec.Decode(&u.Object); err != nil {
			if errors.Is(err, io.EOF) {
				break
			}
			return nil, err
		}
		if u.Object == nil {
			continue
		}
		data, err := u.MarshalJSON()
		if err != nil {
			return nil, err
		}
		switch u.GetKind() {
		case "ValidatingAdmissionPolicy":
			p := &v1.ValidatingAdmissionPolicy{}
			if err := yaml.UnmarshalStrict(data, p); err != nil {
				return nil, fmt.Errorf("%s: %w", u.GetName(), err)
			}
			if p.Spec.ParamKind != nil || p.Spec.MatchConstraints == nil || p.Spec.MatchConstraints.ObjectSelector != nil && len(p.Spec.MatchConstraints.ObjectSelector.MatchLabels)+len(p.Spec.MatchConstraints.ObjectSelector.MatchExpressions) > 0 ||
				len(p.Spec.MatchConstraints.ExcludeResourceRules) > 0 || p.Spec.MatchConstraints.MatchPolicy != nil && *p.Spec.MatchConstraints.MatchPolicy == v1.Exact {
				return nil, fmt.Errorf("policy %s uses something vap-eval does not model", p.Name)
			}
			v := compilePolicy(p)
			if err := v.CompileError(); err != nil {
				return nil, fmt.Errorf("policy %s does not compile: %w", p.Name, err)
			}
			byName[p.Name] = &policy{vap: p, validator: v}
			order = append(order, p.Name)
		case "ValidatingAdmissionPolicyBinding":
			b := &v1.ValidatingAdmissionPolicyBinding{}
			if err := yaml.UnmarshalStrict(data, b); err != nil {
				return nil, fmt.Errorf("%s: %w", u.GetName(), err)
			}
			if b.Spec.MatchResources != nil || b.Spec.ParamRef != nil {
				return nil, fmt.Errorf("binding %s uses something vap-eval does not model", b.Name)
			}
			bindings = append(bindings, b)
		}
	}
	for _, b := range bindings {
		p, ok := byName[b.Spec.PolicyName]
		if !ok {
			return nil, fmt.Errorf("binding %s names no policy in the file: %s", b.Name, b.Spec.PolicyName)
		}
		if slices.Contains(b.Spec.ValidationActions, v1.Deny) {
			p.deny = true
		}
	}
	if len(order) == 0 {
		return nil, fmt.Errorf("%s has no ValidatingAdmissionPolicy", path)
	}
	out := make([]*policy, 0, len(order))
	for _, n := range order {
		out = append(out, byName[n])
	}
	return out, nil
}

// compilePolicy is the API server's compilePolicy
// (k8s.io/apiserver/pkg/admission/plugin/policy/validating/plugin.go), which
// is not exported.
func compilePolicy(p *v1.ValidatingAdmissionPolicy) validating.Validator {
	optionalVars := cel.OptionalVariableDeclarations{HasParams: false, HasAuthorizer: true}
	expressionOptionalVars := cel.OptionalVariableDeclarations{HasParams: false, HasAuthorizer: false}
	failurePolicy := p.Spec.FailurePolicy
	compiler, err := cel.NewCompositedCompiler(environment.MustBaseEnvSet(environment.DefaultCompatibilityVersion()))
	if err != nil {
		return validating.NewValidator(nil, nil, nil, nil, failurePolicy, err)
	}
	vars := make([]cel.NamedExpressionAccessor, len(p.Spec.Variables))
	for i, v := range p.Spec.Variables {
		vars[i] = &validating.Variable{Name: v.Name, Expression: v.Expression}
	}
	compiler.CompileAndStoreVariables(vars, optionalVars, environment.StoredExpressions)
	var matcher matchconditions.Matcher
	if n := len(p.Spec.MatchConditions); n > 0 {
		acc := make([]cel.ExpressionAccessor, n)
		for i := range p.Spec.MatchConditions {
			acc[i] = (*matchconditions.MatchCondition)(&p.Spec.MatchConditions[i])
		}
		matcher = matchconditions.NewMatcher(compiler.CompileCondition(acc, optionalVars, environment.StoredExpressions), failurePolicy, "policy", "validate", p.Name)
	}
	validations := make([]cel.ExpressionAccessor, len(p.Spec.Validations))
	messages := make([]cel.ExpressionAccessor, len(p.Spec.Validations))
	for i, v := range p.Spec.Validations {
		validations[i] = &validating.ValidationCondition{Expression: v.Expression, Message: v.Message, Reason: v.Reason}
		if v.MessageExpression != "" {
			messages[i] = &validating.MessageExpressionCondition{MessageExpression: v.MessageExpression}
		}
	}
	return validating.NewValidator(
		compiler.CompileCondition(validations, optionalVars, environment.StoredExpressions),
		matcher,
		compiler.CompileCondition(nil, optionalVars, environment.StoredExpressions),
		compiler.CompileCondition(messages, expressionOptionalVars, environment.StoredExpressions),
		failurePolicy,
		nil,
	)
}

// run returns "allowed" or "refused", and the refusals' messages.
func run(policies []*policy, users map[string]string, c testCase) (string, string, error) {
	op := admission.Operation(c.Operation)
	if !slices.Contains([]admission.Operation{admission.Create, admission.Update, admission.Delete}, op) {
		return "", "", fmt.Errorf("operation %q", c.Operation)
	}
	if c.Want != "allowed" && c.Want != "refused" {
		return "", "", fmt.Errorf("want %q: allowed or refused", c.Want)
	}
	var obj, old *unstructured.Unstructured
	if c.Object != nil {
		obj = &unstructured.Unstructured{Object: c.Object}
	}
	if c.OldObject != nil {
		old = &unstructured.Unstructured{Object: c.OldObject}
	}
	if (op == admission.Delete) != (obj == nil) || (op == admission.Create) != (old == nil) {
		return "", "", errors.New("CREATE has an object only, UPDATE both, DELETE an oldObject only")
	}
	ref := obj
	if ref == nil {
		ref = old
	}
	gvk := ref.GroupVersionKind()
	resource := c.Resource
	if resource == "" {
		resource = plural(gvk.Kind)
	}
	gvr := gvk.GroupVersion().WithResource(resource)
	ns := c.Namespace
	if ns == "" {
		ns = ref.GetNamespace()
	}
	name := users[c.User]
	if name == "" {
		name = c.User
	}
	u := &user.DefaultInfo{Name: name, Groups: []string{"system:authenticated"}}
	attr := admission.NewAttributesRecord(objOrNil(obj), objOrNil(old), gvk, ns, ref.GetName(), gvr, "", op, nil, false, u)
	va := &admission.VersionedAttributes{Attributes: attr, VersionedKind: gvk, VersionedObject: objOrNil(obj), VersionedOldObject: objOrNil(old)}
	var namespace *corev1.Namespace
	if ns != "" {
		labels := map[string]string{"kubernetes.io/metadata.name": ns}
		for k, v := range c.NamespaceLabels {
			labels[k] = v
		}
		namespace = &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns, Labels: labels}}
	}
	authz := grants(c.Allow)
	var msgs []string
	for _, p := range policies {
		ok, err := matches(p.vap, gvr, op, namespace)
		if err != nil {
			return "", "", fmt.Errorf("policy %s: %w", p.vap.Name, err)
		}
		if !ok {
			continue
		}
		res := p.validator.Validate(context.Background(), gvr, va, nil, namespace, celconfig.RuntimeCELCostBudget, authz)
		for _, d := range res.Decisions {
			if d.Action == validating.ActionDeny && p.deny {
				m := d.Message
				if d.Evaluation == validating.EvalError {
					m = "error: " + m
				}
				msgs = append(msgs, p.vap.Name+": "+m)
			}
		}
	}
	if len(msgs) > 0 {
		return "refused", strings.Join(msgs, "; "), nil
	}
	return "allowed", "", nil
}

// objOrNil gives a nil interface for a nil object, never a typed nil.
func objOrNil(u *unstructured.Unstructured) runtime.Object {
	if u == nil {
		return nil
	}
	return u
}

func matches(p *v1.ValidatingAdmissionPolicy, gvr schema.GroupVersionResource, op admission.Operation, ns *corev1.Namespace) (bool, error) {
	mc := p.Spec.MatchConstraints
	if mc.NamespaceSelector != nil && ns != nil {
		sel, err := metav1.LabelSelectorAsSelector(mc.NamespaceSelector)
		if err != nil {
			return false, err
		}
		if !sel.Matches(labels.Set(ns.Labels)) {
			return false, nil
		}
	}
	for _, r := range mc.ResourceRules {
		if (has(r.APIGroups, gvr.Group)) && has(r.Resources, gvr.Resource) && hasOp(r.Operations, op) {
			return true, nil
		}
	}
	return false, nil
}

func has(list []string, s string) bool { return slices.Contains(list, "*") || slices.Contains(list, s) }

func hasOp(list []v1.OperationType, op admission.Operation) bool {
	return slices.Contains(list, v1.OperationAll) || slices.Contains(list, v1.OperationType(op))
}

// plural is enough for the kinds the chart's policies match.
func plural(kind string) string {
	k := strings.ToLower(kind)
	// policy -> policies, but gateway -> gateways.
	if len(k) > 1 && strings.HasSuffix(k, "y") && !strings.ContainsAny(k[len(k)-2:len(k)-1], "aeiou") {
		return strings.TrimSuffix(k, "y") + "ies"
	}
	return k + "s"
}

// grants is an authorizer that allows only the listed checks.
type grants []string

func (g grants) Authorize(_ context.Context, a authorizer.Attributes) (authorizer.Decision, string, error) {
	r := a.GetAPIGroup() + "/" + a.GetResource()
	if a.GetSubresource() != "" {
		r += "/" + a.GetSubresource()
	}
	if slices.Contains(g, a.GetVerb()+" "+r) {
		return authorizer.DecisionAllow, "", nil
	}
	return authorizer.DecisionNoOpinion, "", nil
}
