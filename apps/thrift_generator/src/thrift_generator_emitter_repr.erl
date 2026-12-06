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

-module(thrift_generator_emitter_repr).

-moduledoc """
Emission of the direct representation converters a record-mode types
module carries: `repr_to_wire_<struct>/1` and `repr_from_wire_<struct>/2`
with literal field atoms and binary names, registered in `repr_index/1`.

`thrift_runtime_record` probes the index once per struct and caches the
function pair in persistent_term, the same dispatch contract the codec
indexes use. The emitted converters must match the descriptor engine of
`thrift_runtime_record` exactly: tuple inputs skip `undefined` fields, map
inputs accept the binary field name first and the field atom second and
keep present `undefined` values, `record` targets carry every declared
field (missing as `undefined`), `map`/`struct` targets carry the present
fields only, and a native target mints the record with every declared
field in declaration order. Nested values convert through named
helpers instead of inline nesting: a struct reference goes through a
wrapper around the public `thrift_runtime_record` entry points — the
entry keeps its routing (map inputs on the descriptor engine, native
values through `thrift_runtime_native`) and its `undef` fallback to
hand-written modules — and every container goes through its own
numbered converter whose body is one shallow expression, so the deep
chains stay inside the 120-column source budget.

Only record-mode structs get converters: sum unions, map-mode and
native-mode structs stay on the descriptor engine (`repr_index` answers
`error` for them), as do hand-written modules without the index.
""".

-export([source_forms/2]).

-export_type([items/0]).

-include("thrift_generator_model.hrl").

-import(thrift_generator_codec_ast, [
    v/1,
    at/1,
    clause/3,
    'case'/2,
    lc/2,
    map_empty/0,
    map_put/3,
    bin_lit/1,
    list_lit/1,
    tuple_t/1,
    remote/3,
    literal/1,
    call_local/2
]).

-include("thrift_generator_form.hrl").

-type ast() :: thrift_generator_codec_ast:ast().
-type item() :: thrift_generator_emitter_syntax:item().
-type items() :: thrift_generator_emitter_syntax:items().

%%--------------------------------------------------------------------
%% Module source
%%--------------------------------------------------------------------

%% The converters live in their own `<mod>_types_repr' module: the types
%% module's codec sections stay byte-identical to a build without
%% converters, and generated-code layout is a measured performance
%% variable (BEAM code layout sensitivity). Modules without convertible
%% structs emit no repr module at all. The runtime calls the per-struct
%% converters by cached name, so they are exported alongside the index.

-spec source_forms(#tg_module{}, #ectx{}) -> [{module(), items(), undefined}].
source_forms(Mod, Ctx) ->
    Structs = [S || S <- Mod#tg_module.structs, convertible(S)],
    case Structs of
        [] ->
            [];
        _ ->
            ReprMod = repr_module(Mod),
            EnumContainers = planned_containers(Structs, Ctx),
            Plan = conv_plan(EnumContainers, struct_refs(Structs, Ctx), types_module(Mod)),
            Forms =
                thrift_generator_emitter_syntax:header(ReprMod, Mod#tg_module.path) ++
                    [{attribute, ?ANNO, moduledoc, false}] ++
                    thrift_generator_emitter_syntax:exports_forms(export_entries(Structs)) ++
                    lists:append([
                        to_wire_forms(S, Ctx, Plan) ++ from_wire_forms(S, Mod, Ctx, Plan)
                     || S <- Structs
                    ]) ++
                    ref_wrapper_forms(Structs, Mod, Ctx) ++
                    conv_forms(EnumContainers, Plan) ++
                    index_forms(Structs),
            [{ReprMod, Forms, undefined}]
    end.

-spec repr_module(#tg_module{}) -> module().
repr_module(Mod) ->
    TypesMod = thrift_generator_names:types_module_atom(Mod#tg_module.name),
    binary_to_atom(<<(atom_to_binary(TypesMod, utf8))/binary, "_repr">>, utf8).

-spec export_entries([#tg_struct{}]) -> [{atom(), arity()}].
export_entries(Structs) ->
    [{repr_index, 1}] ++
        lists:append([
            [{to_wire_name(S), 1}, {from_wire_name(S), 2}]
         || S <- Structs
        ]).

%%--------------------------------------------------------------------
%% Module forms
%%--------------------------------------------------------------------

%% v1 covers the default record mode only; the index answers `error'
%% for every other definition and the runtime keeps its descriptor path.

-spec convertible(#tg_struct{}) -> boolean().
convertible(S) ->
    %% An empty union has no value to convert; its dead converter would
    %% only grow the module.
    thrift_generator_ir:has_record(S) andalso
        not (S#tg_struct.kind =:= union andalso S#tg_struct.fields =:= []).

-spec to_wire_name(#tg_struct{}) -> atom().
to_wire_name(S) ->
    prefixed_name(<<"repr_to_wire_">>, S).

-spec from_wire_name(#tg_struct{}) -> atom().
from_wire_name(S) ->
    prefixed_name(<<"repr_from_wire_">>, S).

-spec prefixed_name(binary(), #tg_struct{}) -> atom().
prefixed_name(Prefix, S) ->
    binary_to_atom(<<Prefix/binary, (thrift_generator_names:snake(S#tg_struct.name))/binary>>, utf8).

-spec index_forms([#tg_struct{}]) -> [item()].
index_forms(Structs) ->
    Clauses =
        [
            clause([bin_lit(S#tg_struct.name)], none, [
                tuple_t([at(ok), tuple_t([at(to_wire_name(S)), at(from_wire_name(S))])])
            ])
         || S <- Structs
        ] ++ [clause([v("_")], none, [at(error)])],
    [
        {attribute, ?ANNO, spec,
            {{repr_index, 1}, [
                thrift_generator_codec_ast:fun_type(
                    [{type, ?ANNO, binary, [{integer, ?ANNO, 0}, {integer, ?ANNO, 8}]}],
                    {type, ?ANNO, union, [
                        {type, ?ANNO, tuple, [
                            {atom, ?ANNO, ok},
                            {type, ?ANNO, tuple, [
                                {type, ?ANNO, atom, []},
                                {type, ?ANNO, atom, []}
                            ]}
                        ]},
                        {atom, ?ANNO, error}
                    ]}
                )
            ]}},
        {function, ?ANNO, repr_index, 1, Clauses}
    ].

%%--------------------------------------------------------------------
%% Nested-struct wrappers
%%--------------------------------------------------------------------

%% Every struct referenced from a convertible struct's field types gets
%% a named wrapper around the public `thrift_runtime_record` entry: the
%% container folds and field cases call the short local name instead of
%% carrying the descriptor literal inline (deep folds printed past the
%% 120-column budget under its hanging indents). The wrappers change
%% nothing about the conversion itself - the entry keeps its map/native
%% routing and its undef fallback to hand-written modules. Same-module
%% references get the short name; cross-module ones carry the defining
%% module. Names are a pure function of the reference, so a snake name
%% spanning a module-atom boundary is a generation error, not a silent
%% collision. A module whose structs reference no other structs emits
%% no wrappers.

-spec ref_wrapper_forms([#tg_struct{}], #tg_module{}, #ectx{}) -> [item()].
ref_wrapper_forms(Structs, Mod, Ctx) ->
    TypesMod = types_module(Mod),
    Refs = struct_refs(Structs, Ctx),
    check_ref_names(Refs, TypesMod),
    lists:append([
        [
            {function, ?ANNO, ref_fun(to, Module, Name, TypesMod), 1, [
                clause([v("Value")], none, [
                    remote(thrift_runtime_record, to_wire, [
                        literal({struct, {ref, Module, Name}}),
                        v("Value")
                    ])
                ])
            ]},
            {function, ?ANNO, ref_fun(from, Module, Name, TypesMod), 2, [
                clause([v("Repr"), v("Value")], none, [
                    remote(thrift_runtime_record, from_wire, [
                        literal({struct, {ref, Module, Name}}),
                        v("Value"),
                        v("Repr")
                    ])
                ])
            ]}
        ]
     || {Module, Name} <- Refs
    ]).

-spec struct_refs([#tg_struct{}], #ectx{}) -> [{module(), binary()}].
struct_refs(Structs, Ctx) ->
    lists:usort([
        Ref
     || S <- Structs,
        F <- S#tg_struct.fields,
        Ref <- refs_in_type(field_type(F, Ctx))
    ]).

-spec refs_in_type(thrift_generator_codec_common:wire_type()) -> [{module(), binary()}].
refs_in_type({struct, {ref, Module, Name}}) ->
    [{Module, Name}];
refs_in_type({list, Elem}) ->
    refs_in_type(Elem);
refs_in_type({set, Elem}) ->
    refs_in_type(Elem);
refs_in_type({set, Elem, _Impl}) ->
    refs_in_type(Elem);
refs_in_type({map, Key, Val}) ->
    refs_in_type(Key) ++ refs_in_type(Val);
refs_in_type(_) ->
    [].

-spec check_ref_names([{module(), binary()}], module()) -> ok.
check_ref_names(Refs, TypesMod) ->
    To = [ref_fun(to, Module, Name, TypesMod) || {Module, Name} <- Refs],
    From = [ref_fun(from, Module, Name, TypesMod) || {Module, Name} <- Refs],
    case length(lists:usort(To)) =:= length(To) andalso length(lists:usort(From)) =:= length(From) of
        true ->
            ok;
        false ->
            erlang:error({repr_ref_name_clash, TypesMod, Refs})
    end.

-spec ref_fun(to | from, module(), binary(), module()) -> atom().
ref_fun(Direction, Module, Name, TypesMod) ->
    Prefix =
        case Direction of
            to -> <<"to_wire_ref_">>;
            from -> <<"from_wire_ref_">>
        end,
    Snake = thrift_generator_names:snake(Name),
    case Module =:= TypesMod of
        true ->
            binary_to_atom(<<Prefix/binary, Snake/binary>>, utf8);
        false ->
            binary_to_atom(
                <<Prefix/binary, Snake/binary, "_of_", (atom_to_binary(Module, utf8))/binary>>,
                utf8
            )
    end.

%%--------------------------------------------------------------------
%% Container converters
%%--------------------------------------------------------------------

%% Every container type under a convertible struct's fields converts
%% through its own named function (`to_wire_conv_<N>`/`from_wire_conv_<N>`,
%% numbered by first appearance), and a map's fold is a named function
%% too (`..._fold`): nested containers call each other by name instead of
%% nesting comprehensions and folds inside the field cases, where the
%% hanging indents of deep chains printed far past the 120-column budget.
%% Each converter body is one shallow expression. The shapes (element
%% copies, `sets`/`ordsets` list conversions, fold construction) match
%% the inline ones they replace value-for-value.

%% The plan maps every converting wire type - containers and referenced
%% structs alike - to its per-direction function name; field cases look
%% their field type up and call it, and anything outside the plan
%% (scalars, enums) converts as itself.

-type conv_plan() :: #{thrift_generator_codec_common:wire_type() => {atom(), atom()}}.

-spec planned_containers([#tg_struct{}], #ectx{}) -> [{pos_integer(), thrift_generator_codec_common:wire_type()}].
planned_containers(Structs, Ctx) ->
    Containers = unique_types([
        container_types(field_type(F, Ctx))
     || S <- Structs,
        F <- S#tg_struct.fields
    ]),
    enumerate(Containers).

-spec conv_plan([{pos_integer(), thrift_generator_codec_common:wire_type()}], [{module(), binary()}], module()) ->
    conv_plan().
conv_plan(EnumContainers, Refs, TypesMod) ->
    maps:from_list(
        [
            {T, {conv_fun(to, I), conv_fun(from, I)}}
         || {I, T} <- EnumContainers
        ] ++
            [
                {{struct, {ref, Module, Name}}, {
                    ref_fun(to, Module, Name, TypesMod), ref_fun(from, Module, Name, TypesMod)
                }}
             || {Module, Name} <- Refs
            ]
    ).

-spec container_types(thrift_generator_codec_common:wire_type()) -> [thrift_generator_codec_common:wire_type()].
container_types({list, Elem} = T) ->
    [T | container_types(Elem)];
container_types({set, Elem} = T) ->
    [T | container_types(Elem)];
container_types({set, Elem, _Impl} = T) ->
    [T | container_types(Elem)];
container_types({map, Key, Val} = T) ->
    [T | container_types(Key) ++ container_types(Val)];
container_types(_) ->
    [].

unique_types(Types) ->
    {Rev, _} = lists:foldl(
        fun(T, {Acc, Seen}) ->
            case sets:is_element(T, Seen) of
                true -> {Acc, Seen};
                false -> {[T | Acc], sets:add_element(T, Seen)}
            end
        end,
        {[], sets:new([{version, 2}])},
        lists:append(Types)
    ),
    lists:reverse(Rev).

enumerate(List) ->
    lists:zip(lists:seq(1, length(List)), List).

-spec conv_fun(to | from, pos_integer()) -> atom().
conv_fun(Direction, I) ->
    Prefix =
        case Direction of
            to -> <<"to_wire_conv_">>;
            from -> <<"from_wire_conv_">>
        end,
    binary_to_atom(<<Prefix/binary, (integer_to_binary(I))/binary>>, utf8).

-spec conv_fold_fun(to | from, pos_integer()) -> atom().
conv_fold_fun(Direction, I) ->
    Prefix =
        case Direction of
            to -> <<"to_wire_conv_">>;
            from -> <<"from_wire_conv_">>
        end,
    binary_to_atom(<<Prefix/binary, (integer_to_binary(I))/binary, "_fold">>, utf8).

%% One pair of forms per planned container type: the direction-specific
%% converter plus the map fold. A from-converter carries the target
%% representation through a named fold function, so the `maps:fold'
%% argument stays a shallow anonymous dispatch.

-spec conv_forms([{pos_integer(), thrift_generator_codec_common:wire_type()}], conv_plan()) -> [item()].
conv_forms(EnumTypes, Plan) ->
    lists:append([
        to_conv_forms(I, T, Plan) ++ from_conv_forms(I, T, Plan)
     || {I, T} <- EnumTypes
    ]).

to_conv_forms(I, {map, KeyType, ValType}, Plan) ->
    Fun = conv_fun(to, I),
    FoldFun = conv_fold_fun(to, I),
    [
        {function, ?ANNO, Fun, 1, [
            clause([v("Value")], none, [
                remote(maps, fold, [fun_ref(FoldFun, 3), map_empty(), v("Value")])
            ])
        ]},
        {function, ?ANNO, FoldFun, 3, [
            clause([v("K0"), v("E0"), v("Acc0")], none, [
                map_put(
                    v("Acc0"),
                    to_conv_call(KeyType, v("K0"), Plan),
                    to_conv_call(ValType, v("E0"), Plan)
                )
            ])
        ]}
    ];
to_conv_forms(I, {set, Elem, sets}, Plan) ->
    conv_lc_forms(conv_fun(to, I), Elem, Plan, fun(Value) -> remote(sets, to_list, [Value]) end);
to_conv_forms(I, T, Plan) when element(1, T) =:= list; element(1, T) =:= set ->
    conv_lc_forms(conv_fun(to, I), elem_type(T), Plan, fun(Value) -> Value end).

from_conv_forms(I, {map, KeyType, ValType}, Plan) ->
    Fun = conv_fun(from, I),
    FoldFun = conv_fold_fun(from, I),
    %% The representation rides into the fold; the named fold function
    %% binds it underscored when neither side of the map converts (the
    %% generated modules compile with warnings_as_errors).
    FoldRepr = repr_var(planned(KeyType, Plan) orelse planned(ValType, Plan)),
    [
        {function, ?ANNO, Fun, 2, [
            clause([v("Repr"), v("Value")], none, [
                remote(maps, fold, [
                    {'fun', ?ANNO,
                        {clauses, [
                            clause([v("K0"), v("E0"), v("Acc0")], none, [
                                call_local(FoldFun, [v("Repr"), v("K0"), v("E0"), v("Acc0")])
                            ])
                        ]}},
                    map_empty(),
                    v("Value")
                ])
            ])
        ]},
        {function, ?ANNO, FoldFun, 4, [
            clause([FoldRepr, v("K0"), v("E0"), v("Acc0")], none, [
                map_put(
                    v("Acc0"),
                    from_conv_call(KeyType, v("K0"), FoldRepr, Plan),
                    from_conv_call(ValType, v("E0"), FoldRepr, Plan)
                )
            ])
        ]}
    ];
from_conv_forms(I, {set, Elem, sets}, Plan) ->
    conv_from_set_forms(conv_fun(from, I), Elem, Plan, sets);
from_conv_forms(I, {set, Elem, ordset}, Plan) ->
    conv_from_set_forms(conv_fun(from, I), Elem, Plan, ordsets);
from_conv_forms(I, T, Plan) when
    element(1, T) =:= list; element(1, T) =:= set
->
    Fun = conv_fun(from, I),
    Repr = repr_var(planned(elem_type(T), Plan)),
    [
        {function, ?ANNO, Fun, 2, [
            clause([Repr, v("Value")], none, [
                lc(from_conv_call(elem_type(T), v("E0"), Repr, Plan), [
                    {generate, ?ANNO, v("E0"), v("Value")}
                ])
            ])
        ]}
    ].

%% The comprehension converter: one named function whose body is the
%% shallow comprehension over the element conversion (or the element
%% itself when the plan holds no entry for it). `Wrap` reshapes the
%% source value where the set implementation demands it (`sets` runs on
%% `sets:to_list/1').

conv_lc_forms(Fun, Elem, Plan, Wrap) ->
    [
        {function, ?ANNO, Fun, 1, [
            clause([v("Value")], none, [
                lc(to_conv_call(Elem, v("E0"), Plan), [
                    {generate, ?ANNO, v("E0"), Wrap(v("Value"))}
                ])
            ])
        ]}
    ].

conv_from_set_forms(Fun, Elem, Plan, Module) ->
    Repr = repr_var(planned(Elem, Plan)),
    [
        {function, ?ANNO, Fun, 2, [
            clause([Repr, v("Value")], none, [
                remote(Module, from_list, [
                    lc(from_conv_call(Elem, v("E0"), Repr, Plan), [
                        {generate, ?ANNO, v("E0"), v("Value")}
                    ])
                ])
            ])
        ]}
    ].

planned(Type, Plan) ->
    maps:is_key(Type, Plan).

repr_var(true) ->
    v("Repr");
repr_var(false) ->
    v("_Repr").

to_conv_call(Type, Var, Plan) ->
    case Plan of
        #{Type := {Fun, _ToOther}} -> call_local(Fun, [Var]);
        _ -> Var
    end.

from_conv_call(Type, Var, Repr, Plan) ->
    case Plan of
        #{Type := {_ToOther, Fun}} -> call_local(Fun, [Repr, Var]);
        _ -> Var
    end.

%% `fun Name/Arity' as a value: raw name and arity in the abstract
%% format.

fun_ref(Fun, Arity) ->
    {'fun', ?ANNO, {function, Fun, Arity}}.

elem_type({list, Elem}) ->
    Elem;
elem_type({set, Elem}) ->
    Elem;
elem_type({set, Elem, _Impl}) ->
    Elem.

%%--------------------------------------------------------------------
%% repr_to_wire_<struct>/1
%%--------------------------------------------------------------------

-spec to_wire_forms(#tg_struct{}, #ectx{}, conv_plan()) -> [item()].
to_wire_forms(S, Ctx, Plan) ->
    Fields = S#tg_struct.fields,
    Tag = tag(S, Ctx),
    Vars = [v("F" ++ integer_to_list(I)) || I <- lists:seq(1, length(Fields))],
    %% Tuple input: `undefined' fields are skipped (struct_to_wire).
    Indexed = lists:zip(Fields, lists:seq(1, length(Fields))),
    TupleBody = maps_chain([
        skip_undefined_step(Field, I, Var, Ctx, Plan)
     || {{Field, I}, Var} <- lists:zip(Indexed, Vars)
    ]),
    %% Map input: the binary name wins over the field atom, a present
    %% key converts even when its value is `undefined'
    %% (declared_to_wire), `__struct__' is identity metadata.
    MapVar = v("M"),
    MapBody = maps_chain([
        map_key_step(Field, I, MapVar, Ctx, Plan)
     || {Field, I} <- lists:zip(Fields, lists:seq(1, length(Fields)))
    ]),
    [
        {function, ?ANNO, to_wire_name(S), 1, [
            clause([tuple_t([at(Tag) | Vars])], none, TupleBody),
            clause([MapVar], [remote(erlang, is_map, [MapVar])], MapBody),
            clause([v("Value")], none, [
                remote(erlang, error, [tuple_t([at(value_does_not_match_type), v("Value")])])
            ])
        ]}
    ].

%%--------------------------------------------------------------------
%% repr_from_wire_<struct>/2
%%--------------------------------------------------------------------

-spec from_wire_forms(#tg_struct{}, #tg_module{}, #ectx{}, conv_plan()) -> [item()].
from_wire_forms(S, Mod, Ctx, Plan) ->
    Fields = S#tg_struct.fields,
    Tag = tag(S, Ctx),
    %% record target: every declared field, missing as `undefined'
    %% (struct_from_wire).
    Indexed = lists:zip(Fields, lists:seq(1, length(Fields))),
    %% A fieldless struct never reads the input: bind it as `_Value' to
    %% keep warnings_as_errors quiet, and skip the empty chain.
    ValueVar =
        case Fields of
            [] -> v("_Value");
            _ -> v("Value")
        end,
    RecordBody = tuple_t([
        at(Tag)
        | [field_or_undefined(F, I, at(record), Ctx, Plan) || {F, I} <- Indexed]
    ]),
    %% map/struct targets keep the present fields only (wire_to_fields).
    MapBody = maps_chain([present_field_step(F, I, at(map), Ctx, Plan) || {F, I} <- Indexed]),
    StructChain = maps_chain([present_field_step(F, I, at(struct), Ctx, Plan) || {F, I} <- Indexed]),
    StructBody =
        case Fields of
            [] -> [map_assoc(map_empty(), at('__struct__'), at(Tag))];
            _ -> StructChain ++ [map_assoc(lists:last(StructChain), at('__struct__'), at(Tag))]
        end,
    %% Native records carry every declared field in declaration order,
    %% missing ones as `undefined' (thrift_runtime_native:create/3).
    NativeBody = remote(thrift_runtime_native, create, [
        at(types_module(Mod)),
        at(Tag),
        list_lit([
            tuple_t([at(field_atom(F#tg_field.name)), field_or_undefined(F, I, at(native), Ctx, Plan)])
         || {F, I} <- Indexed
        ])
    ]),
    [
        {function, ?ANNO, from_wire_name(S), 2, [
            clause([at(record), ValueVar], none, [RecordBody]),
            clause([at(map), ValueVar], none, MapBody),
            clause([at(struct), ValueVar], none, StructBody),
            clause([at(native), ValueVar], none, [NativeBody])
        ]}
    ].

%%--------------------------------------------------------------------
%% Field-level shapes
%%--------------------------------------------------------------------

%% A flat chain `Acc1 = case ..., Acc2 = case ..., ...' over `#{}':
%% each step is a case answering the accumulator unchanged when the
%% field is absent. The chain MUST stay flat: embedding the accumulator
%% into the case branches doubles the form tree per field (2^N on wide
%% structs — a 100-field Insanity hung the compiler).

-spec maps_chain([fun((ast()) -> ast())]) -> [ast()].
maps_chain(Steps) ->
    {FormsRev, LastAcc} = lists:foldl(
        fun(Step, {Forms, Acc}) ->
            Out = acc_var(length(Forms) + 1),
            Form = {match, ?ANNO, Out, Step(Acc)},
            {[Form | Forms], Out}
        end,
        {[], map_empty()},
        Steps
    ),
    lists:reverse(FormsRev, [LastAcc]).

acc_var(I) ->
    v("Acc" ++ integer_to_list(I)).

%% `Acc#{K => V}' as a VALUE: the flat chain binds it outside. Creating
%% the map outright on an empty literal base avoids the compiler's
%% "expression updates a literal" warning (generated modules compile
%% with warnings_as_errors).

-spec map_assoc(ast(), ast(), ast()) -> ast().
map_assoc({map, _, []}, K, V) ->
    {map, ?ANNO, [{map_field_assoc, ?ANNO, K, V}]};
map_assoc(Acc, K, V) ->
    map_put(Acc, K, V).

-spec skip_undefined_step(#tg_field{}, pos_integer(), ast(), #ectx{}, conv_plan()) ->
    fun((ast()) -> ast()).
skip_undefined_step(Field, I, Var, Ctx, Plan) ->
    Val = value_var(I),
    Key = bin_lit(Field#tg_field.name),
    Type = field_type(Field, Ctx),
    fun(Acc) ->
        'case'(Var, [
            clause([at(undefined)], none, [Acc]),
            clause([Val], none, [map_assoc(Acc, Key, to_wire_expr(Type, Val, Plan))])
        ])
    end.

%% Deeply nested map-pattern cases stress the BEAM match compiler on
%% wide structs, so map reads are `maps:find' chains: plain tuple
%% patterns compile linearly and the binary-name-first precedence stays
%% explicit.

-spec map_key_step(#tg_field{}, pos_integer(), ast(), #ectx{}, conv_plan()) ->
    fun((ast()) -> ast()).
map_key_step(Field, I, MapVar, Ctx, Plan) ->
    Val = value_var(I),
    Key = bin_lit(Field#tg_field.name),
    Type = field_type(Field, Ctx),
    fun(Acc) ->
        'case'(remote(maps, find, [Key, MapVar]), [
            clause([tuple_t([at(ok), Val])], none, [
                map_assoc(Acc, Key, to_wire_expr(Type, Val, Plan))
            ]),
            clause([at(error)], none, [atom_key_step(Field, Val, Key, Type, MapVar, Acc, Plan)])
        ])
    end.

atom_key_step(Field, Val, Key, Type, MapVar, Acc, Plan) ->
    'case'(remote(maps, find, [at(field_atom(Field#tg_field.name)), MapVar]), [
        clause([tuple_t([at(ok), Val])], none, [
            map_assoc(Acc, Key, to_wire_expr(Type, Val, Plan))
        ]),
        clause([at(error)], none, [Acc])
    ]).

-spec field_or_undefined(#tg_field{}, pos_integer(), ast(), #ectx{}, conv_plan()) -> ast().
field_or_undefined(Field, I, Repr, Ctx, Plan) ->
    Val = value_var(I),
    'case'(remote(maps, find, [bin_lit(Field#tg_field.name), v("Value")]), [
        clause([tuple_t([at(ok), Val])], none, [
            from_wire_expr(field_type(Field, Ctx), Val, Repr, Plan)
        ]),
        clause([at(error)], none, [at(undefined)])
    ]).

-spec present_field_step(#tg_field{}, pos_integer(), ast(), #ectx{}, conv_plan()) ->
    fun((ast()) -> ast()).
present_field_step(Field, I, Repr, Ctx, Plan) ->
    Val = value_var(I),
    WireName = bin_lit(Field#tg_field.name),
    Key = at(field_atom(Field#tg_field.name)),
    Type = field_type(Field, Ctx),
    fun(Acc) ->
        'case'(remote(maps, find, [WireName, v("Value")]), [
            clause([tuple_t([at(ok), Val])], none, [
                map_assoc(Acc, Key, from_wire_expr(Type, Val, Repr, Plan))
            ]),
            clause([at(error)], none, [Acc])
        ])
    end.

%% Every field case binds its own variable: Erlang's single assignment
%% forbids reusing one name across the sibling cases of a clause body.

-spec value_var(pos_integer()) -> ast().
value_var(I) ->
    v("V" ++ integer_to_list(I)).

%%--------------------------------------------------------------------
%% Value conversion expressions
%%--------------------------------------------------------------------

%% Scalars and enums are representation-invariant; anything in the plan
%% (containers and referenced structs) converts by calling its named
%% function, and anything outside it converts as itself. A field case
%% is therefore one short call - the nesting lives in the named
%% converters, not under the field cases' hanging indents.

-spec to_wire_expr(thrift_generator_codec_common:wire_type(), ast(), conv_plan()) -> ast().
to_wire_expr(Type, Value, Plan) ->
    case Plan of
        #{Type := {ToFun, _FromFun}} -> call_local(ToFun, [Value]);
        _ -> Value
    end.

-spec from_wire_expr(thrift_generator_codec_common:wire_type(), ast(), ast(), conv_plan()) -> ast().
from_wire_expr(Type, Value, Repr, Plan) ->
    case Plan of
        #{Type := {_ToFun, FromFun}} -> call_local(FromFun, [Repr, Value]);
        _ -> Value
    end.

%%--------------------------------------------------------------------
%% Naming (mirrors thrift_generator_emitter's rules)
%%--------------------------------------------------------------------

-spec field_type(#tg_field{}, #ectx{}) -> thrift_generator_codec_common:wire_type().
field_type(Field, Ctx) ->
    thrift_generator_ir:type_desc(Field#tg_field.type, Ctx).

-spec field_atom(binary()) -> atom().
field_atom(Name) ->
    thrift_generator_ir:field_atom(Name).

-spec tag(#tg_struct{}, #ectx{}) -> atom().
tag(S, Ctx) ->
    thrift_generator_ir:record_tag_of(S, thrift_generator_names:current_prefix(Ctx)).

-spec types_module(#tg_module{}) -> module().
types_module(Mod) ->
    thrift_generator_names:types_module_atom(Mod#tg_module.name).
