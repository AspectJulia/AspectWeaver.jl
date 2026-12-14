module introductions

// Ordinary methods f(x::Target [, y::T [, z::U]]) in one Julia scope.
// T and U independently range over Int and String. Trailing defaults
// generate every typed prefix from shortest to longest, inclusive.
// Two targets x two names x seven positional signatures give 28 method keys.
enum Target { Box, Bag }
enum MethodName { Probe, Shift }
enum Signature { Unary, IntArg, StringArg, IntInt, IntString, StringInt, StringString }

abstract sig Definition {
  target: one Target,
  method: one MethodName,
  shortest, longest: one Signature
}
sig Original extends Definition {}
abstract sig Candidate extends Definition {}
lone sig First, Second, Third extends Candidate {}

fun shorter: Signature -> Signature {
  (IntInt + IntString) -> IntArg + (StringInt + StringString) -> StringArg
  + (IntArg + StringArg) -> Unary
}
fact WellFormed {
  all d: Definition | d.shortest in d.longest.*shorter
  some Third implies some Second
  some Second implies some First
}

fun precedes: Candidate -> Candidate { First -> (Second + Third) + Second -> Third }
fun prior[c: Candidate]: set Definition { Original + precedes.c }

// Compute the keys Julia creates, then compare to the keys already present.
fun signatures[d: Definition]: set Signature {
  d.longest.*shorter & d.shortest.*(~shorter)
}
pred scanAccepts[c: Candidate] {
  no p: prior[c] | c.target = p.target and c.method = p.method
                   and some (signatures[c] & signatures[p])
}
pred accepts { all c: Candidate | scanAccepts[c] }

// Independent specification: two declarations can supply the same method
// iff each required prefix fits the other's full signature. Original-original
// pairs are outside weave's introduction checks.
pred overwrite[a, b: Definition] {
  a.target = b.target
  a.method = b.method
  a.shortest in b.longest.*shorter
  b.shortest in a.longest.*shorter
}
pred hasOverwrite {
  (some c: Candidate, o: Original | overwrite[c, o])
  or (some disj c, d: Candidate | overwrite[c, d])
}
assert AcceptedNoOverwrite { accepts implies not hasOverwrite }
assert RejectsPriorConflict {
  all c: Candidate | (some p: prior[c] | overwrite[p, c]) implies not scanAccepts[c]
}
assert AcceptsDisjoint { not hasOverwrite implies accepts }

// A faulty collision check registers only the full positional signatures.
pred mutantAccepts {
  all c: Candidate | no p: prior[c] |
    c.target = p.target and c.method = p.method and c.longest = p.longest
}
assert MutantNoOverwrite { mutantAccepts implies not hasOverwrite }

pred Disjoint {
  accepts
  some o: Original | {
    o.method = First.method and o.target = First.target
    o.longest + First.longest in IntArg + StringArg
    o.longest != First.longest
    o.target != Second.target and o.method = Second.method
    some (signatures[o] & signatures[Second]) and Second.shortest != Second.longest
  }
}
pred OriginalCollision {
  some o: Original | overwrite[o, First] and First.longest != o.longest
}
pred PartialTriple {
  overwrite[First, Third]
  not overwrite[First, Second]
  not overwrite[Second, Third]
  First.longest != Third.longest
}

run Disjoint for 7 but exactly 1 Original, exactly 2 Candidate expect 1
run OriginalCollision for 7 but exactly 1 Original, exactly 1 Candidate expect 1
run PartialTriple for 7 but exactly 0 Original, exactly 3 Candidate expect 1
check AcceptedNoOverwrite for 7 but 2 Original, 3 Candidate expect 0
check RejectsPriorConflict for 7 but 2 Original, 3 Candidate expect 0
check AcceptsDisjoint for 7 but 2 Original, 3 Candidate expect 0
check MutantNoOverwrite for 7 but 2 Original, 3 Candidate expect 1
