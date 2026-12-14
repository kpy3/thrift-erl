%% Copyright 2026 Sergei Yelin
%%
%% Licensed under the Apache License, Version 2.0 (the "License");
%% you may not use this file except in compliance with the License.
%% You may obtain a copy of the License at
%%
%%    http://www.apache.org/licenses/LICENSE-2.0
%%
%% Unless required by applicable law or agreed to in writing, software
%% distributed under the License is distributed on an "AS IS" BASIS,
%% WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
%% See the License for the specific language governing permissions and
%% limitations under the License.

-module(thrift_generator_codec_ast).

-moduledoc """
The raw `erl_parse` vocabulary every emitter builds its forms with:
variables, literals, calls, clauses, case and match expressions, maps,
binary segments, list comprehensions, type nodes, plus the shared
clause shapes and step chains of the wire-codec loops.

The forms go to `thrift_generator_emitter_syntax:format/1`, the single
renderer. Everything here is protocol-agnostic — the binary- and
compact-specific shapes (fixed width headers, length prefixes) stay in
their emitters.
""".

-export([
    v/1,
    i/1,
    at/1,
    call_local/2,
    remote/3,
    tuple_t/1,
    tuple_pat/1,
    tuple_t_type/1,
    cons/2,
    nil/0,
    list_lit/1,
    clause/3,
    error_clause/0,
    ok_bind_clause/2,
    ok3_bind_clause/3,
    mismatch_tail/1,
    mismatch_fn_tail/0,
    more_tail/0,
    other_tail/0,
    other_clause/1,
    ok_steps/2,
    'case'/2,
    lc/2,
    match/2,
    map/1,
    map_update/2,
    map_field_assoc/2,
    map_field_exact/2,
    map_exact/2,
    map_empty/0,
    map_put/3,
    bin_seg/3,
    bin_pat/1,
    bin_lit/1,
    name_lit/1,
    ok_t/1,
    ok3/2,
    err_encode/1,
    err_decode/1,
    mismatch/1,
    literal/1,
    atom_concat/2,
    encode_entry_clause/1,
    encode_error_clause/0,
    union_check/2,
    required_check/2,
    required_bits/1,
    required_bit/2,
    full_mask/1,
    missing_names/2,
    key_filter/3,
    enum_from_clauses/3,
    integer_guard/2,
    sequence_encoder_form/3,
    sequence_encode_elements_form/2,
    sequence_decode_elements_form/3,
    map_decode_pairs_form/5,
    base_present_clause/5,
    base_field_clauses/5,
    term_type/0,
    raw_type/1,
    base_erlang_type/1,
    user_type/1,
    remote_type/2,
    undefined_union/1,
    ok_error_type/3,
    error_term_type/1,
    fun_type/2,
    t_map_exact/0,
    t_map_loose/0,
    t_ok/1,
    t_ok3/2,
    t_error/0,
    t_union/1,
    spec_form/3,
    children/1
]).

-include("thrift_generator_form.hrl").

-include("thrift_generator_model.hrl").

%% A raw `erl_parse` node: an expression, a pattern, a clause, a type
%% node or a whole form.

-type ast() ::
    erl_parse:abstract_expr()
    | erl_parse:abstract_type()
    | erl_parse:abstract_clause()
    | erl_parse:abstract_form().

%% What one step of an `ok_steps/2' chain binds out of its `{ok, _}'
%% answer: a variable by name, or — as `{pat, Pattern}' — a pattern the
%% answer carries (a nested tuple).

-type ok_bind() :: string() | {pat, ast()}.

%% The ok clause of one step: what it binds, or the same with the guard
%% it carries.

-type ok_head() :: [ok_bind()] | {[ok_bind()], none | [ast()]}.

%% One step: the call it runs, its ok clause and the clauses after it.

-type ok_step() :: {ast(), ok_head(), [ast()]}.

-export_type([ast/0, ok_step/0]).

-spec children(thrift_generator_codec_common:wire_type()) -> [thrift_generator_codec_common:wire_type()].
children({list, T}) -> [T];
children({set, T, _Impl}) -> [T];
children({map, K, V}) -> [K, V];
children(_) -> [].

%%--------------------------------------------------------------------
%% AST helpers (raw erl_parse trees)
%%--------------------------------------------------------------------

-spec v(string()) -> ast().
v(Name) ->
    {var, ?ANNO, list_to_atom(Name)}.

-spec i(integer()) -> ast().
i(N) ->
    {integer, ?ANNO, N}.

-spec at(atom()) -> ast().
at(A) ->
    {atom, ?ANNO, A}.

-spec call_local(atom(), [ast()]) -> ast().
call_local(F, Args) ->
    {call, ?ANNO, {atom, ?ANNO, F}, Args}.

-spec remote(module(), atom(), [ast()]) -> ast().
remote(M, F, Args) ->
    {call, ?ANNO, {remote, ?ANNO, {atom, ?ANNO, M}, {atom, ?ANNO, F}}, Args}.

-spec tuple_t([ast()]) -> ast().
tuple_t(Elements) ->
    {tuple, ?ANNO, Elements}.

-spec tuple_pat([ast()]) -> ast().
tuple_pat(Elements) ->
    {tuple, ?ANNO, Elements}.

-spec tuple_t_type([ast()]) -> ast().
tuple_t_type(Elements) ->
    {type, ?ANNO, tuple, Elements}.

-spec cons(ast(), ast()) -> ast().
cons(H, T) ->
    {cons, ?ANNO, H, T}.

-spec nil() -> ast().
nil() ->
    {nil, ?ANNO}.

-spec list_lit([ast()]) -> ast().
list_lit(Elements) ->
    lists:foldr(fun cons/2, nil(), Elements).

%% The guard is an ergonomic single guard sequence (`none` or a flat
%% test list); the modern abstract format wants `[]` for no guard and a
%% list of sequences otherwise, so both shapes are translated here.

-spec clause([ast()], none | [ast()], [ast()]) -> erl_parse:abstract_clause().
clause(Patterns, Guard, Body) ->
    {clause, ?ANNO, Patterns, guard_sequence(Guard), Body}.

-spec guard_sequence(none | [ast()]) -> [[ast()]].
guard_sequence(none) ->
    [];
guard_sequence(Tests) ->
    [Tests].

%% The `{error, _} = Err -> Err` passthrough shared by every fallible
%% step of the generated code.

-spec error_clause() -> ast().
error_clause() ->
    clause([{match, ?ANNO, tuple_t([at(error), v("_")]), v("Err")}], none, [v("Err")]).

%% The clause shapes shared by the generated code: binding the payload
%% of an {ok, ...} result and the fall-through tails of value cases.

-spec ok_bind_clause(ast(), ast()) -> ast().
ok_bind_clause(Bind, Body) ->
    clause([tuple_t([at(ok), Bind])], none, [Body]).

-spec ok3_bind_clause(ast(), ast(), ast()) -> ast().
ok3_bind_clause(BindValue, BindRest, Body) ->
    clause([tuple_t([at(ok), BindValue, BindRest])], none, [Body]).

-spec mismatch_tail(ast()) -> ast().
mismatch_tail(V) ->
    clause([v("_")], none, [err_encode(mismatch(V))]).

%% Function-clause tail for the container helpers: unlike the case
%% clauses above there is no outer binding to fall back on, so the head
%% must bind the value it reports.

-spec mismatch_fn_tail() -> ast().
mismatch_fn_tail() ->
    clause([v("Value")], none, [err_encode(mismatch(v("Value")))]).

-spec more_tail() -> ast().
more_tail() ->
    clause([v("_")], none, [at(more)]).

-spec other_tail() -> ast().
other_tail() ->
    other_clause("Other").

%% The catch-all with an optional explicit name: cases that NEST (an
%% inline element decode inside the loop case that consumes it) must not
%% reuse the variable, or erl_lint reports the rebinding as unsafe.

-spec other_clause(string()) -> ast().
other_clause(Name) ->
    clause([v(Name)], none, [v(Name)]).

%% A chain of fallible steps: `case Call of {ok, Binds...} -> Next;
%% Tails end' nested one level per step, so a failed step hands its
%% answer straight up. Each step is the call it runs, what its `{ok, _}'
%% clause binds and the clauses after it (the `{error, _} = Err -> Err'
%% passthrough, an `Other -> Other' tail, the `more -> more' passthrough
%% — in the order a hand-written case lists them). `Inner' is the body
%% of the innermost ok clause.

-spec ok_steps([ok_step()], ast()) -> ast().
ok_steps([], Inner) ->
    Inner;
ok_steps([{Call, Head, Tails} | Rest], Inner) ->
    'case'(Call, [ok_clause(Head, ok_steps(Rest, Inner)) | Tails]).

-spec ok_clause(ok_head(), ast()) -> erl_parse:abstract_clause().
ok_clause(Binds, Body) when is_list(Binds) ->
    ok_clause({Binds, none}, Body);
ok_clause({Binds, Guard}, Body) ->
    clause([tuple_t([at(ok) | [bind(Bind) || Bind <- Binds]])], Guard, [Body]).

-spec bind(ok_bind()) -> ast().
bind(Name) when is_list(Name) ->
    v(Name);
bind({pat, Pattern}) ->
    Pattern.

-spec 'case'(ast(), [ast()]) -> ast().
'case'(Expr, Clauses) ->
    {'case', ?ANNO, Expr, Clauses}.

-spec lc(ast(), [ast()]) -> ast().
lc(Template, Qualifiers) ->
    {lc, ?ANNO, Template, Qualifiers}.

-spec map_exact(ast(), ast()) -> ast().
map_exact(K, V) ->
    {map, ?ANNO, [{map_field_exact, ?ANNO, K, V}]}.

-spec map_empty() -> ast().
map_empty() ->
    {map, ?ANNO, []}.

-spec map_put(ast(), ast(), ast()) -> ast().
map_put(Base, K, V) ->
    map_update(Base, [map_field_assoc(K, V)]).

%% A literal map expression and an update of `Base` by several fields.

-spec map([ast()]) -> ast().
map(Fields) ->
    {map, ?ANNO, Fields}.

-spec map_update(ast(), [ast()]) -> ast().
map_update(Base, Fields) ->
    {map, ?ANNO, Base, Fields}.

-spec map_field_assoc(ast(), ast()) -> ast().
map_field_assoc(K, V) ->
    {map_field_assoc, ?ANNO, K, V}.

-spec map_field_exact(ast(), ast()) -> ast().
map_field_exact(K, V) ->
    {map_field_exact, ?ANNO, K, V}.

-spec match(ast(), ast()) -> ast().
match(Pattern, Expr) ->
    {match, ?ANNO, Pattern, Expr}.

-spec bin_seg(ast(), ast() | default, [atom()] | default) -> ast().
bin_seg(Expr, Size, Types) ->
    {bin, ?ANNO, [{bin_element, ?ANNO, Expr, Size, Types}]}.

-spec bin_pat([{ast(), ast() | default, [atom()] | default}]) -> ast().
bin_pat(Segments) ->
    {bin, ?ANNO, [{bin_element, ?ANNO, P, S, T} || {P, S, T} <- Segments]}.

-spec bin_lit(binary()) -> ast().
bin_lit(Bin) ->
    bin_chars(binary_to_list(Bin)).

-spec bin_chars(string()) -> ast().
bin_chars(Chars) ->
    {bin, ?ANNO, [{bin_element, ?ANNO, {string, ?ANNO, Chars}, default, default}]}.

-spec name_lit(binary()) -> ast().
name_lit(Bin) ->
    bin_lit(Bin).

-spec ok_t(ast()) -> ast().
ok_t(Value) ->
    tuple_t([at(ok), Value]).

-spec ok3(ast(), ast()) -> ast().
ok3(Value, Rest) ->
    tuple_t([at(ok), Value, Rest]).

-spec err_encode(ast()) -> ast().
err_encode(Reason) ->
    tuple_t([at(error), tuple_t([at(encode), Reason])]).

-spec err_decode(ast()) -> ast().
err_decode(Reason) ->
    tuple_t([at(error), tuple_t([at(decode), Reason])]).

-spec mismatch(ast()) -> ast().
mismatch(Value) ->
    tuple_t([at(value_does_not_match_type), Value]).

%% Binaries holding printable text print as `<<"text">>' at any depth —
%% the byte-list form would swamp the generated descriptors. A binary
%% that is not printable UTF-8 stays a string segment too: erl_pp prints
%% its bytes escaped.

-spec literal(term()) -> ast().
literal(Term) when is_atom(Term) ->
    at(Term);
literal(Term) when is_binary(Term) ->
    case printable(Term) of
        true -> bin_chars(unicode:characters_to_list(Term, utf8));
        false -> bin_lit(Term)
    end;
literal(Term) when is_integer(Term) ->
    i(Term);
literal(Term) when is_list(Term) ->
    list_lit([literal(Element) || Element <- Term]);
literal(Term) when is_tuple(Term) ->
    tuple_t([literal(Element) || Element <- tuple_to_list(Term)]);
literal(Term) when is_map(Term) ->
    {map, ?ANNO, [map_field_assoc(literal(Key), literal(Value)) || Key := Value <- Term]};
literal(Term) ->
    erl_parse:abstract(Term).

%% Printable per the unicode range: UTF-8 text (Cyrillic doc strings,
%% string constants) prints as `<<"текст">>', raw byte strings keep
%% their bytes.

-spec printable(binary()) -> boolean().
printable(Bin) ->
    case unicode:characters_to_list(Bin, utf8) of
        Chars when is_list(Chars) -> io_lib:printable_unicode_list(Chars);
        _ -> false
    end.

-spec atom_concat(atom(), binary()) -> atom().
atom_concat(Atom, Suffix) ->
    binary_to_atom(<<(atom_to_binary(Atom, utf8))/binary, Suffix/binary>>, utf8).

%%--------------------------------------------------------------------
%% Struct entry checks
%%--------------------------------------------------------------------

%% The entry clauses of a specialized encode function: the map guard with
%% the value_does_not_match_type fallthrough, mirroring the generic
%% engines' non-map struct handling.

-spec encode_entry_clause(ast()) -> ast().
encode_entry_clause(CheckBody) ->
    clause([v("Value")], [remote(erlang, is_map, [v("Value")])], [CheckBody]).

-spec encode_error_clause() -> ast().
encode_error_clause() ->
    %% The same shape as the container mismatch tail: bind the value and
    %% report it.
    mismatch_fn_tail().

%% The union check counts present fields arithmetically (declaration
%% order); the required check matches the required keys in one map
%% pattern and builds the missing names (declaration order) only on the
%% error branch — both mirror check_present_fields of the generic
%% engines, without an intermediate list on the valid path. `Call' is
%% the protocol-specific handoff expression (the first chain function
%% with its arguments).

-spec union_check([#tg_field{}], ast()) -> ast().
union_check([], _Call) ->
    %% An empty union can never carry exactly one field.
    err_encode(at(union_empty));
union_check(Fields, Call) ->
    Counts = [
        'case'(remote(maps, is_key, [name_lit(F#tg_field.name), v("Value")]), [
            clause([at(true)], none, [i(1)]),
            clause([at(false)], none, [i(0)])
        ])
     || F <- Fields
    ],
    Sum = lists:foldl(fun(C, Acc) -> {op, ?ANNO, '+', Acc, C} end, hd(Counts), tl(Counts)),
    'case'(Sum, [
        clause([i(1)], none, [Call]),
        clause([i(0)], none, [err_encode(at(union_empty))]),
        clause([v("_")], none, [err_encode(at(union_multiple))])
    ]).

-spec required_check([#tg_field{}], ast()) -> ast().
required_check(Fields, Call) ->
    Required = [F || F <- Fields, F#tg_field.required =:= required],
    case Required of
        [] ->
            Call;
        _ ->
            Present =
                {map, ?ANNO, [{map_field_exact, ?ANNO, name_lit(F#tg_field.name), v("_")} || F <- Required]},
            Names = [name_lit(F#tg_field.name) || F <- Required],
            'case'(v("Value"), [
                clause([Present], none, [Call]),
                clause([v("_")], none, [
                    err_encode(
                        tuple_t([
                            at(missing_required_fields),
                            lc(v("N"), [
                                {generate, ?ANNO, v("N"), list_lit(Names)}, key_filter(v("N"), v("Value"), false)
                            ])
                        ])
                    )
                ])
            ])
    end.

%% Required-presence tracking on the decode side: one bit per required
%% field in ascending id order. The loop carries the mask, a decoded
%% required field sets its bit with `bor', and the stop byte matches the
%% full mask as a literal; the missing names are rebuilt only on the
%% error branch. The order is deterministic ascending id — the generic
%% engines iterate their required map, whose order coincides only for
%% small (flatmap) maps.

-spec required_bits([#tg_field{}]) -> [{integer(), pos_integer(), binary()}].
required_bits(Fields) ->
    Required = lists:keysort(#tg_field.id, [F || F <- Fields, F#tg_field.required =:= required]),
    [
        {F#tg_field.id, 1 bsl (I - 1), F#tg_field.name}
     || {I, F} <- lists:zip(lists:seq(1, length(Required)), Required)
    ].

-spec required_bit(integer(), [{integer(), pos_integer(), binary()}]) -> pos_integer().
required_bit(Id, Bits) ->
    {value, {Id, Bit, _Name}} = lists:keysearch(Id, 1, Bits),
    Bit.

-spec full_mask([{integer(), pos_integer(), binary()}]) -> non_neg_integer().
full_mask(Bits) ->
    lists:foldl(fun({_Id, Bit, _Name}, Acc) -> Acc bor Bit end, 0, Bits).

%% `[N || {B, N} <- [{Bit, Name}, ...], Seen band B =:= 0]' — the pairs
%% literal rides in ascending id order, and so do the missing names.

-spec missing_names([{integer(), pos_integer(), binary()}], ast()) -> ast().
missing_names(Bits, Seen) ->
    Pairs = list_lit([tuple_t([i(Bit), name_lit(Name)]) || {_Id, Bit, Name} <- Bits]),
    lc(v("N"), [
        {generate, ?ANNO, tuple_pat([v("B"), v("N")]), Pairs},
        {op, ?ANNO, '=:=', {op, ?ANNO, 'band', Seen, v("B")}, i(0)}
    ]).

%% Comprehension filters are bare expressions in the abstract format.

-spec key_filter(ast(), ast(), boolean()) -> ast().
key_filter(N, Map, true) ->
    remote(maps, is_key, [N, Map]);
key_filter(N, Map, false) ->
    {op, ?ANNO, 'not', remote(maps, is_key, [N, Map])}.

%% The enum decoder table shared by the binary and compact emitters:
%% one clause per {Value, Atom} descriptor entry answering {ok, Atom,
%% Rest}, with the dynamic-integer fallback binding the raw value.

-spec enum_from_clauses([{integer(), atom()}], ast(), ast()) -> [ast()].
enum_from_clauses(Desc, Int, R) ->
    [
        clause([i(Value)], none, [ok3(at(Atom), R)])
     || {Value, Atom} <- Desc
    ] ++ [clause([v("_")], none, [ok3(Int, R)])].

%% The type/range guard sequence of every guarded base-int encode site:
%% `is_integer(V), V >= Min, V =< Max' for the signed width of the base
%% type (JSON folds the two range tests into one `andalso' — it builds
%% that shape from the second and third elements of this list).

-spec integer_guard(i8 | i16 | i32 | i64, ast()) -> [ast()].
integer_guard(B, V) ->
    Bits = int_bits(B),
    [
        remote(erlang, is_integer, [V]),
        {op, ?ANNO, '>=', V, i(-(1 bsl (Bits - 1)))},
        {op, ?ANNO, '=<', V, i((1 bsl (Bits - 1)) - 1)}
    ].

-spec int_bits(i8 | i16 | i32 | i64) -> 8 | 16 | 32 | 64.
int_bits(i8) -> 8;
int_bits(i16) -> 16;
int_bits(i32) -> 32;
int_bits(i64) -> 64.

%%--------------------------------------------------------------------
%% Shared container and base-field shapes
%%--------------------------------------------------------------------

%% The `Enc/1' form of a list/set container helper, identical for the
%% binary and compact emitters: the is_list entry clause wraps the
%% `_elems/1' recursion and prepends the protocol-specific `Header'
%% (its own list, so the rendered body is `[Header, Es]'), and the
%% mismatch tail reports the whole value.

-spec sequence_encoder_form(atom(), atom(), ast()) -> ast().
sequence_encoder_form(Enc, EncElems, Header) ->
    {function, ?ANNO, Enc, 1, [
        clause([v("Values")], [remote(erlang, is_list, [v("Values")])], [
            'case'(call_local(EncElems, [v("Values")]), [
                ok_bind_clause(v("Es"), ok_t(list_lit([Header, v("Es")]))),
                error_clause()
            ])
        ]),
        mismatch_fn_tail()
    ]}.

%% The clause body of the `_elems/1' encode helper: the empty list is
%% `{ok, []}', a cons cell encodes the head through the caller-supplied
%% `EncodeElem' expression and recurses on the tail, threading the
%% encoded iodata.

-spec sequence_encode_elements_form(atom(), ast()) -> [ast()].
sequence_encode_elements_form(EncElems, EncodeElem) ->
    [
        clause([nil()], none, [ok_t(nil())]),
        clause([cons(v("V"), v("Rest"))], none, [
            ok_steps(
                [
                    {EncodeElem, ["E"], [error_clause()]},
                    {call_local(EncElems, [v("Rest")]), ["RestIo"], [error_clause()]}
                ],
                ok_t(cons(v("E"), v("RestIo")))
            )
        ])
    ].

%% The clause body of the `_elems/3' decode helper: the count-down stop
%% clause reverses the accumulator, the loop clause decodes one element
%% through the caller-supplied `DecodeElem' expression and recurses.
%% `CatchAll' is passed in because a nested decode rebinds the fall-through
%% variable: binary uses `Other', compact uses `OtherLoop', and the name
%% must not collide with any variable the decode expression binds.

-spec sequence_decode_elements_form(atom(), ast(), ast()) -> [ast()].
sequence_decode_elements_form(DecElems, DecodeElem, CatchAll) ->
    decode_loop_clauses(
        ok3(remote(lists, reverse, [v("Acc")]), v("Rest")),
        'case'(DecodeElem, [
            ok3_bind_clause(
                v("V"),
                v("Rest"),
                call_local(DecElems, [
                    {op, ?ANNO, '-', v("N"), i(1)}, v("Rest"), cons(v("V"), v("Acc"))
                ])
            ),
            CatchAll
        ])
    ).

%% The clause body of the map `_pairs/3' decode helper: the stop clause
%% answers the accumulator map as-is (wire order is irrelevant on
%% decode), the loop clause decodes key then value through the
%% caller-supplied expressions and puts the pair into the accumulator.
%% The catch-alls are passed in for the same nested-rebinding reason as
%% the sequence loop's: binary uses `Other' for both, compact uses the
%% distinct `OtherPairK'/`OtherPairV'.

-spec map_decode_pairs_form(atom(), ast(), ast(), ast(), ast()) -> [ast()].
map_decode_pairs_form(DecPairs, DecodeKey, DecodeVal, KeyCatchAll, ValueCatchAll) ->
    decode_loop_clauses(
        ok3(v("Acc"), v("Rest")),
        ok_steps(
            [
                {DecodeKey, ["K", "Rest"], [KeyCatchAll]},
                {DecodeVal, ["V", "Rest1"], [ValueCatchAll]}
            ],
            call_local(DecPairs, [
                {op, ?ANNO, '-', v("N"), i(1)}, v("Rest1"), map_put(v("Acc"), v("K"), v("V"))
            ])
        )
    ).

%% The two clauses every count-down decode loop pays: the zero clause
%% answers `StopBody' (the reversed accumulator for sequences, the
%% accumulator itself for maps), the loop clause evaluates `LoopCase' —
%% one decode-and-recurse step built by the caller.

-spec decode_loop_clauses(ast(), ast()) -> [ast()].
decode_loop_clauses(StopBody, LoopCase) ->
    [
        clause([i(0), v("Rest"), v("Acc")], none, [StopBody]),
        clause([v("N"), v("Bin"), v("Acc")], none, [LoopCase])
    ].

%% The present-field clause of a base-type chain link, identical for the
%% binary and compact emitters: the guard-carrying map pattern pays the
%% `Header' and `Payload' into the chunk list after `Next' succeeds.

-spec base_present_clause(ast(), none | [ast()], ast(), ast(), ast()) -> ast().
base_present_clause(MapPat, Guard, Header, Payload, Next) ->
    clause([MapPat], Guard, [
        'case'(Next, [
            ok_bind_clause(v("Rest"), ok_t(cons(list_lit([Header, Payload]), v("Rest")))),
            error_clause()
        ])
    ]).

%% The value-case clauses of a base-type chain link: one present clause
%% per wire shape of the base type, then the unguarded present clause
%% reporting `value_does_not_match_type' exactly like the generic
%% engines. The guards are protocol-independent; `PayloadFun(Base, V)'
%% supplies the protocol-specific payload — a bare AST for every base
%% type except bool, which pays no payload and instead returns the
%% `{TruePayload, FalsePayload}' pair of its two present clauses.
%% Binary passes payloads for bool/uuid too; compact never generates
%% those chain links (uuid fields fail earlier, bools ride the header
%% nibble), so its PayloadFun only sees double/string/binary/i8/i16/
%% i32/i64.

-spec base_field_clauses(atom(), ast(), ast(), ast(), fun((atom(), ast()) -> ast() | {ast(), ast()})) ->
    [ast()].
base_field_clauses(B, Name, Header, Next, PayloadFun) ->
    V = v("V"),
    Present =
        case B of
            bool ->
                {TruePayload, FalsePayload} = PayloadFun(bool, V),
                [
                    base_present_clause(map_exact(Name, at(true)), none, Header, TruePayload, Next),
                    base_present_clause(map_exact(Name, at(false)), none, Header, FalsePayload, Next)
                ];
            double ->
                Guard = [remote(erlang, is_number, [V])],
                [base_present_clause(map_exact(Name, V), Guard, Header, PayloadFun(double, V), Next)];
            S when S =:= string; S =:= binary ->
                Guard = [remote(erlang, is_binary, [V])],
                [base_present_clause(map_exact(Name, V), Guard, Header, PayloadFun(B, V), Next)];
            uuid ->
                Guard = [
                    remote(erlang, is_binary, [V]),
                    {op, ?ANNO, '=:=', call_local(byte_size, [V]), i(16)}
                ],
                [base_present_clause(map_exact(Name, V), Guard, Header, PayloadFun(uuid, V), Next)];
            _ ->
                [base_present_clause(map_exact(Name, V), integer_guard(B, V), Header, PayloadFun(B, V), Next)]
        end,
    Present ++ [clause([map_exact(Name, v("OtherV"))], none, [err_encode(mismatch(v("OtherV")))])].

%%--------------------------------------------------------------------
%% Type nodes
%%--------------------------------------------------------------------

-spec term_type() -> ast().
term_type() ->
    {type, ?ANNO, term, []}.

%% A built-in Erlang type by name (`integer()', `binary()'); `map'
%% alone is the any-arrows form.

-spec raw_type(atom()) -> ast().
raw_type(map) ->
    {type, ?ANNO, map, any};
raw_type(Name) ->
    {type, ?ANNO, Name, []}.

%% The Erlang type of a Thrift base type.

-spec base_erlang_type(atom()) -> ast().
base_erlang_type(bool) ->
    raw_type(boolean);
base_erlang_type(B) when B =:= i8; B =:= i16; B =:= i32; B =:= i64 ->
    raw_type(integer);
base_erlang_type(double) ->
    raw_type(float);
base_erlang_type(S) when S =:= string; S =:= binary; S =:= uuid ->
    raw_type(binary).

%% A named type alias reference (`demo_value()'): sum unions surface in
%% generated types as aliases, and specs reference them by name.

-spec user_type(atom()) -> ast().
user_type(Name) ->
    {user_type, ?ANNO, Name, []}.

-spec remote_type(module(), atom()) -> ast().
remote_type(Module, Name) ->
    Anno = ?ANNO,
    {remote_type, Anno, [{atom, Anno, Module}, {atom, Anno, Name}, []]}.

%% `Type | undefined' — the runtime value of every non-required field
%% may be absent from the wire.

-spec undefined_union(ast()) -> ast().
undefined_union(Type) ->
    Anno = ?ANNO,
    {type, Anno, union, [Type, {atom, Anno, undefined}]}.

%% Shared spec vocabulary: `Ok | ErrorArm', the `{ok, _}' arm built
%% around `OkInner', and the `{error, term()}' arm.

-spec ok_error_type(erl_anno:anno(), ast(), ast()) -> ast().
ok_error_type(Anno, OkInner, ErrorArm) ->
    {type, Anno, union, [
        {type, Anno, tuple, [{atom, Anno, ok}, OkInner]},
        ErrorArm
    ]}.

-spec error_term_type(erl_anno:anno()) -> ast().
error_term_type(Anno) ->
    {type, Anno, tuple, [{atom, Anno, error}, {type, Anno, term, []}]}.

-spec fun_type([ast()], ast()) -> ast().
fun_type(ParamTypes, RetType) ->
    Anno = ?ANNO,
    {type, Anno, 'fun', [{type, Anno, product, ParamTypes}, RetType]}.

%% The spec shapes of the generated wire codecs: the exact (`:=`) and
%% loose (`=>`) wire maps, the `{ok, Value}' answer, the `{error, _}'
%% arm and the unions of a codec spec.

-spec t_map_exact() -> ast().
t_map_exact() ->
    {type, ?ANNO, map, [{type, ?ANNO, map_field_exact, [raw_type(binary), term_type()]}]}.

-spec t_map_loose() -> ast().
t_map_loose() ->
    {type, ?ANNO, map, [{type, ?ANNO, map_field_assoc, [raw_type(binary), term_type()]}]}.

-spec t_ok(ast()) -> ast().
t_ok(Type) ->
    {type, ?ANNO, tuple, [{atom, ?ANNO, ok}, Type]}.

%% The type-level mirror of `ok3/2': the flat `{ok, Value, Rest}' the
%% decode entries answer.

-spec t_ok3(ast(), ast()) -> ast().
t_ok3(A, B) ->
    {type, ?ANNO, tuple, [{atom, ?ANNO, ok}, A, B]}.

-spec t_error() -> ast().
t_error() ->
    error_term_type(?ANNO).

-spec t_union([ast()]) -> ast().
t_union(Options) ->
    {type, ?ANNO, union, Options}.

-spec spec_form(atom(), arity(), [ast()]) -> {attribute, erl_anno:anno(), spec, term()}.
spec_form(Name, Arity, Types) ->
    {attribute, ?ANNO, spec, {{Name, Arity}, Types}}.
