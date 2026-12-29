// Command vap-eval runs the chart's ValidatingAdmissionPolicies on a table of
// admission requests, offline, with the Kubernetes API server's own CEL
// compiler and validator (k8s.io/apiserver). hack/chart-render-tests.sh uses
// it, so a wrong expression fails in CI and not only on a cluster.
//
//	vap-eval -policies <rendered chart> -cases <cases file> -to <Template Operator's user name> [-params <objects>]
//
// For each case, every policy whose match constraints select the request is
// run, as the API server runs it: match conditions, variables, validations and
// message expressions, with the policy's failure policy. A policy refuses only
// when a binding to it has the Deny action. Before any case, every expression
// must compile with the CEL functions of a Kubernetes 1.30 API server for a new
// policy (see newExpressionVersion), or vap-eval stops with exit code 2. The output is one line per case,
// PASS or FAIL; the exit code is 1 when a case fails, 2 on a bad input.
//
// A policy with a paramKind runs with the object its one binding's paramRef
// names (by name, in paramRef's namespace or the request's), from the -params
// file. When there is none, or the case sets noParams, the binding's
// parameterNotFoundAction decides, as in the API server: Allow skips the
// policy, Deny refuses (with failurePolicy Fail).
//
// Not modelled (the chart uses none; a policy or binding that uses one is an
// input error): objectSelector, excludeResourceRules, matchPolicy Exact, a
// resource that is a wildcard with a subresource ("pods/*", "*/exec"), a
// binding's matchResources, a paramRef by selector, and a policy with a
// paramKind and more than one binding.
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
	"k8s.io/apimachinery/pkg/util/version"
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
	// Resource is the plural, with /<subresource> for one (pods/exec).
	Resource string `json:"resource"`
	// RequestName is the name the request is for, when the object has none
	// (a CONNECT's PodExecOptions, a TokenRequest).
	RequestName string `json:"requestName"`
	// ResourceGroup is the request's API group when it differs from the
	// object's (a TokenRequest is authentication.k8s.io, its resource core).
	ResourceGroup *string        `json:"resourceGroup"`
	Object        map[string]any `json:"object"`
	OldObject     map[string]any `json:"oldObject"`
	// Allow lists what the authorizer grants the user, as
	// "<verb> <group>/<resource>[/<subresource>]"; everything else is denied.
	Allow   []string `json:"allow"`
	Want    string   `json:"want"`    // allowed or refused
	Message string   `json:"message"` // a refusal's message contains it
	// NoParams: the object a paramRef names is missing for this case.
	NoParams bool `json:"noParams"`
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
	paramRef  *v1.ParamRef // the binding's, for a policy with a paramKind
}

func main() {
	policiesFile := flag.String("policies", "", "a multi-document YAML file with the policies and their bindings")
	casesPath := flag.String("cases", "", "the cases file")
	to := flag.String("to", "", "Template Operator's user name (system:serviceaccount:<ns>:<name>)")
	paramsFile := flag.String("params", "", "a multi-document YAML file with the objects a paramRef may name")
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
	var params []*unstructured.Unstructured
	if *paramsFile != "" {
		if params, err = loadObjects(*paramsFile); err != nil {
			fmt.Fprintln(os.Stderr, "vap-eval: params:", err)
			os.Exit(2)
		}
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
		got, msg, err := run(policies, params, cf.Users, c)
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

// loadObjects reads every object of a multi-document YAML file.
func loadObjects(path string) ([]*unstructured.Unstructured, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	dec := utilyaml.NewYAMLOrJSONDecoder(f, 4096)
	var out []*unstructured.Unstructured
	for {
		u := &unstructured.Unstructured{}
		if err := dec.Decode(&u.Object); err != nil {
			if errors.Is(err, io.EOF) {
				return out, nil
			}
			return nil, err
		}
		if u.Object != nil {
			out = append(out, u)
		}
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
			if p.Spec.MatchConstraints == nil || p.Spec.MatchConstraints.ObjectSelector != nil && len(p.Spec.MatchConstraints.ObjectSelector.MatchLabels)+len(p.Spec.MatchConstraints.ObjectSelector.MatchExpressions) > 0 ||
				len(p.Spec.MatchConstraints.ExcludeResourceRules) > 0 || p.Spec.MatchConstraints.MatchPolicy != nil && *p.Spec.MatchConstraints.MatchPolicy == v1.Exact {
				return nil, fmt.Errorf("policy %s uses something vap-eval does not model", p.Name)
			}
			for _, r := range p.Spec.MatchConstraints.ResourceRules {
				if len(r.ResourceNames) > 0 || r.Scope != nil && *r.Scope != v1.AllScopes {
					return nil, fmt.Errorf("policy %s: vap-eval does not model resourceNames or a scope", p.Name)
				}
				for _, res := range r.Resources {
					if strings.Contains(res, "/") && strings.Contains(res, "*") {
						return nil, fmt.Errorf("policy %s: vap-eval does not model the resource %q (a wildcard with a subresource)", p.Name, res)
					}
				}
			}
			v, err := compilePolicy(p)
			if err == nil {
				err = v.CompileError()
			}
			if err != nil {
				return nil, fmt.Errorf("policy %s does not compile: %w", p.Name, err)
			}
			byName[p.Name] = &policy{vap: p, validator: v}
			order = append(order, p.Name)
		case "ValidatingAdmissionPolicyBinding":
			b := &v1.ValidatingAdmissionPolicyBinding{}
			if err := yaml.UnmarshalStrict(data, b); err != nil {
				return nil, fmt.Errorf("%s: %w", u.GetName(), err)
			}
			if b.Spec.MatchResources != nil || b.Spec.ParamRef != nil && (b.Spec.ParamRef.Name == "" || b.Spec.ParamRef.Selector != nil) {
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
		switch {
		case p.vap.Spec.ParamKind == nil && b.Spec.ParamRef != nil:
			return nil, fmt.Errorf("binding %s has a paramRef, but policy %s no paramKind", b.Name, p.vap.Name)
		case p.vap.Spec.ParamKind != nil && b.Spec.ParamRef == nil:
			return nil, fmt.Errorf("binding %s has no paramRef for the paramKind of policy %s", b.Name, p.vap.Name)
		case p.vap.Spec.ParamKind != nil && p.paramRef != nil:
			return nil, fmt.Errorf("policy %s has a paramKind and more than one binding: vap-eval does not model it", p.vap.Name)
		case p.vap.Spec.ParamKind != nil:
			p.paramRef = b.Spec.ParamRef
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

// newExpressionVersion is the CEL environment in which the oldest Kubernetes
// the chart supports (values.yaml: Kubernetes 1.30, OpenShift 4.17) compiles a
// new expression: its DefaultCompatibilityVersion, 1.29, one release back so
// that a rollback still reads the policy. A function from 1.30 or later fails
// here. Functions that newer cel-go releases add to unversioned libraries
// (for example optional's first() and last()) are not caught.
var newExpressionVersion = version.MajorMinor(1, 29)

// compilePolicy is the API server's compilePolicy
// (k8s.io/apiserver/pkg/admission/plugin/policy/validating/plugin.go), which
// is not exported. Unlike the API server, which reports a bad expression only
// when it runs, it compiles every expression first, as the API server's
// validation does when the policy is written, and returns every error.
func compilePolicy(p *v1.ValidatingAdmissionPolicy) (validating.Validator, error) {
	hasParams := p.Spec.ParamKind != nil
	optionalVars := cel.OptionalVariableDeclarations{HasParams: hasParams, HasAuthorizer: true}
	expressionOptionalVars := cel.OptionalVariableDeclarations{HasParams: hasParams, HasAuthorizer: false}
	failurePolicy := p.Spec.FailurePolicy
	compiler, err := cel.NewCompositedCompiler(environment.MustBaseEnvSet(newExpressionVersion))
	if err != nil {
		return nil, err
	}
	var errs []error
	check := func(what string, r cel.CompilationResult) {
		if r.Error != nil {
			errs = append(errs, fmt.Errorf("%s: %v", what, r.Error))
		}
	}
	for _, v := range p.Spec.Variables {
		check("variable "+v.Name, compiler.CompileAndStoreVariable(&validating.Variable{Name: v.Name, Expression: v.Expression}, optionalVars, environment.NewExpressions))
	}
	var matcher matchconditions.Matcher
	if n := len(p.Spec.MatchConditions); n > 0 {
		acc := make([]cel.ExpressionAccessor, n)
		for i := range p.Spec.MatchConditions {
			acc[i] = (*matchconditions.MatchCondition)(&p.Spec.MatchConditions[i])
			check("matchCondition "+p.Spec.MatchConditions[i].Name, compiler.CompileCELExpression(acc[i], optionalVars, environment.NewExpressions))
		}
		matcher = matchconditions.NewMatcher(compiler.CompileCondition(acc, optionalVars, environment.NewExpressions), failurePolicy, "policy", "validate", p.Name)
	}
	validations := make([]cel.ExpressionAccessor, len(p.Spec.Validations))
	messages := make([]cel.ExpressionAccessor, len(p.Spec.Validations))
	for i, v := range p.Spec.Validations {
		validations[i] = &validating.ValidationCondition{Expression: v.Expression, Message: v.Message, Reason: v.Reason}
		check(fmt.Sprintf("validation %d", i+1), compiler.CompileCELExpression(validations[i], optionalVars, environment.NewExpressions))
		if v.MessageExpression != "" {
			messages[i] = &validating.MessageExpressionCondition{MessageExpression: v.MessageExpression}
			check(fmt.Sprintf("messageExpression %d", i+1), compiler.CompileCELExpression(messages[i], expressionOptionalVars, environment.NewExpressions))
		}
	}
	if len(errs) > 0 {
		return nil, errors.Join(errs...)
	}
	return validating.NewValidator(
		compiler.CompileCondition(validations, optionalVars, environment.NewExpressions),
		matcher,
		compiler.CompileCondition(nil, optionalVars, environment.NewExpressions),
		compiler.CompileCondition(messages, expressionOptionalVars, environment.NewExpressions),
		failurePolicy,
		nil,
	), nil
}

// run returns "allowed" or "refused", and the refusals' messages.
func run(policies []*policy, params []*unstructured.Unstructured, users map[string]string, c testCase) (string, string, error) {
	op := admission.Operation(c.Operation)
	if !slices.Contains([]admission.Operation{admission.Create, admission.Update, admission.Delete, admission.Connect}, op) {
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
	if (op == admission.Delete) != (obj == nil) || (op == admission.Create || op == admission.Connect) != (old == nil) {
		return "", "", errors.New("CREATE and CONNECT have an object only, UPDATE both, DELETE an oldObject only")
	}
	ref := obj
	if ref == nil {
		ref = old
	}
	gvk := ref.GroupVersionKind()
	resource, sub, _ := strings.Cut(c.Resource, "/")
	if resource == "" {
		resource = plural(gvk.Kind)
	}
	gvr := gvk.GroupVersion().WithResource(resource)
	if c.ResourceGroup != nil {
		gvr = schema.GroupVersionResource{Group: *c.ResourceGroup, Version: "v1", Resource: resource}
	}
	name := c.RequestName
	if name == "" {
		name = ref.GetName()
	}
	ns := c.Namespace
	if ns == "" {
		ns = ref.GetNamespace()
	}
	who := users[c.User]
	if who == "" {
		who = c.User
	}
	u := &user.DefaultInfo{Name: who, Groups: []string{"system:authenticated"}}
	attr := admission.NewAttributesRecord(objOrNil(obj), objOrNil(old), gvk, ns, name, gvr, sub, op, nil, false, u)
	va := &admission.VersionedAttributes{Attributes: attr, VersionedKind: gvk, VersionedObject: objOrNil(obj), VersionedOldObject: objOrNil(old)}
	if ns == "" && len(c.NamespaceLabels) > 0 {
		return "", "", errors.New("namespaceLabels need a namespace (the case's namespace, or the object's)")
	}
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
		ok, err := matches(p.vap, gvr, sub, op, namespace)
		if err != nil {
			return "", "", fmt.Errorf("policy %s: %w", p.vap.Name, err)
		}
		if !ok {
			continue
		}
		var param runtime.Object
		if pk := p.vap.Spec.ParamKind; pk != nil && p.paramRef != nil {
			if !c.NoParams {
				param = findParam(params, pk, p.paramRef, ns)
			}
			if param == nil {
				// The API server: Deny is a configuration error, which the
				// failure policy decides; Allow skips the policy.
				na := p.paramRef.ParameterNotFoundAction
				if na != nil && *na == v1.DenyAction && p.deny && (p.vap.Spec.FailurePolicy == nil || *p.vap.Spec.FailurePolicy == v1.Fail) {
					msgs = append(msgs, p.vap.Name+": error: no params found for policy binding with `Deny` parameterNotFoundAction")
				}
				continue
			}
		}
		res := p.validator.Validate(context.Background(), gvr, va, param, namespace, celconfig.RuntimeCELCostBudget, authz)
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

// findParam returns the object a paramRef names, or nil: its kind is the
// paramKind, its namespace the paramRef's, or the request's when that is empty.
func findParam(params []*unstructured.Unstructured, pk *v1.ParamKind, ref *v1.ParamRef, requestNs string) runtime.Object {
	ns := ref.Namespace
	if ns == "" {
		ns = requestNs
	}
	for _, o := range params {
		if o.GetAPIVersion() == pk.APIVersion && o.GetKind() == pk.Kind && o.GetNamespace() == ns && o.GetName() == ref.Name {
			return o
		}
	}
	return nil
}

// objOrNil gives a nil interface for a nil object, never a typed nil.
func objOrNil(u *unstructured.Unstructured) runtime.Object {
	if u == nil {
		return nil
	}
	return u
}

func matches(p *v1.ValidatingAdmissionPolicy, gvr schema.GroupVersionResource, sub string, op admission.Operation, ns *corev1.Namespace) (bool, error) {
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
		res := gvr.Resource
		if sub != "" {
			res += "/" + sub // "*" matches no subresource, as in the API server
		}
		if (has(r.APIGroups, gvr.Group)) && (slices.Contains(r.Resources, res) || sub == "" && has(r.Resources, res)) && hasOp(r.Operations, op) {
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
	// policy -> policies, but gateway -> gateways; ingress -> ingresses.
	if strings.HasSuffix(k, "s") {
		return k + "es"
	}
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
