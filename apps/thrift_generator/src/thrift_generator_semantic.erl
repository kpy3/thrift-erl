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

-module(thrift_generator_semantic).

-moduledoc """
Semantic analysis: turns documents loaded by `thrift_generator_loader`
into the validated `#tg_model{}` IR consumed by the code emitter.

The pass numbers enum members and implicit field ids, resolves type,
constant and enum references, merges inherited service functions and
validates the result: duplicate names and field ids, union field
requiredness, oneway function shapes, throw clauses pointing at
exceptions, unresolved type references, typedef cycles and constant
type mismatches. Type references resolve once, to the module and name
of their definition; inherited service functions keep the parent's
resolved references. All errors are collected as `{File, Loc, Message}`
triples before failing, where `Loc` is a line number or a
`{Line, Column}` pair (whatever the error site knows).
""".

-export([analyze/1, analyze/2]).

-export_type([sem_error/0, loc/0, generate_semantic_opts/0]).

-include("thrift_generator.hrl").
-include("thrift_generator_model.hrl").

-type def_kind() :: struct | union | exception | enum | typedef | service | const.
%% An error position: a plain line number, or a {Line, Column} pair
%% when the site has the opening token's column (columns are 1-based).

-type loc() :: non_neg_integer() | {non_neg_integer(), non_neg_integer()}.

-type sem_error() :: {File :: binary(), Loc :: loc(), Message :: binary()}.

%% The resolution of one definition name during analysis: which module
%% the definition lives in, its name within that module and its kind.
%% (The model carries the public resolved_ref() shape from
%% thrift_generator.hrl; this index entry is internal to the pass.)

-type def_ref() :: {Module :: binary(), Name :: binary(), def_kind()}.

%% Invocation-wide option axes of analyze/2 (mirrored by the generate
%% and check frontends); every axis is optional and applies only where
%% the IDL carries no explicit annotation. `protocols' rides the same
%% map (the frontends pass one shared map through) but is an
%% emission-level axis: the semantic pass reads its axes by key and
%% never touches it.

-type generate_semantic_opts() :: #{
    repr => record | map | native,
    union_type => record | sum,
    set => list | sets | ordset,
    typedef_type => alias | nominal,
    enum_case => preserve | lower,
    protocols => [binary | compact | json]
}.

%% Per-module analysis context. The `all_*` indexes cover every loaded
%% module (for cross-module references); `analyzed` holds modules that
%% finished before this one — the loader's root-first list reversed
%% gives dependencies first, so `extends` into included modules can
%% look up finished models.

-record(ctx, {
    module = undefined :: binary() | undefined,
    file = undefined :: binary() | undefined,
    %% the set implementation seeded by the invocation-wide `set'
    %% option and overridden per file by the namespace's erl.set
    set_default = list :: list | sets | ordset,
    %% the union representation seeded by the invocation-wide
    %% `union_type' option and overridden per file by the namespace's
    %% erl.union_type (record by default, tagged-tuple sums via "sum")
    union_default = record :: record | sum,
    %% the typedef flavor seeded by the invocation-wide `typedef_type'
    %% option; explicit erl.type annotations always win (there is no
    %% file-wide default for this axis)
    typedef_default = alias :: alias | nominal,
    %% the invocation-wide representation for definitions without an
    %% explicit erl.struct_type (the generator's --repr option; unions
    %% keep their own axis and never take this injection)
    repr_default = record :: record | map | native,
    %% the enum member atom casing seeded by the invocation-wide
    %% `enum_case' option and overridden per file by the namespace's
    %% erl.enum_case (members surface as declared by default; `lower'
    %% lowercases the derived atoms for interop with runtimes whose
    %% generators lowercase IDL enum members)
    enum_case_default = preserve :: preserve | lower,
    all_defs = #{} :: #{binary() => #{binary() => def_kind()}},
    %% include basename (the Apache qualification spelling) -> module
    %% name: `payment_resource.PaymentResource` resolves through this
    %% when no module is literally named payment_resource
    include_modules = #{} :: #{binary() => binary()},
    all_const_values = #{} :: #{binary() => #{binary() => const_value()}},
    %% enum name -> [{declared member name, member name as surfaced}]
    all_enum_members = #{} :: #{binary() => #{binary() => [{binary(), binary()}]}},
    all_typedefs = #{} :: #{binary() => #{binary() => thrift_type()}},
    analyzed = #{} :: #{binary() => #tg_module{}},
    errors = [] :: [sem_error()]
}).

-doc """
Analyzes loaded documents (root first, as returned by the loader) into
a model, or returns every validation error found.
""".
-spec analyze([#tg_loaded{}]) -> {ok, #tg_model{}} | {error, [sem_error()]}.
analyze(Loaded) ->
    analyze(Loaded, #{}).

-doc """
Analyzes with invocation-wide options. Each axis applies only to
definitions without an explicit annotation: `repr` (`record`, the
default, `map` or `native`) is the representation for structures and
exceptions without `erl.struct_type`, `union_type` (`record` or `sum`)
is the union representation for unions without `erl.union_type`, `set`
(`list`, the default, `sets` or `ordset`) is the set implementation for
sets without `erl.set`, and `typedef_type` (`alias`, the default, or
`nominal`) is the typedef flavor for typedefs without `erl.type`. A
file-wide namespace default (`erl.set`, `erl.union_type` on the
namespace header) overrides the option for its file.
""".
-spec init_ctx(generate_semantic_opts()) -> #ctx{}.
init_ctx(Opts) ->
    #ctx{
        all_defs = #{},
        include_modules = #{},
        all_const_values = #{},
        all_enum_members = #{},
        all_typedefs = #{},
        repr_default = maps:get(repr, Opts, record),
        union_default = maps:get(union_type, Opts, record),
        set_default = maps:get(set, Opts, list),
        typedef_default = maps:get(typedef_type, Opts, alias),
        enum_case_default = maps:get(enum_case, Opts, preserve),
        analyzed = #{}
    }.

-spec analyze([#tg_loaded{}], generate_semantic_opts()) ->
    {ok, #tg_model{}} | {error, [sem_error()]}.
analyze(Loaded, Opts) ->
    Ctx0 = init_ctx(Opts),
    Ctx1 = Ctx0#ctx{
        all_defs = index_defs(Loaded, fun def_kind/1),
        include_modules = include_module_index(Loaded),
        all_const_values = index_defs(Loaded, fun const_value_of/1),
        all_enum_members = index_enum_members(Loaded, Opts),
        all_typedefs = index_defs(Loaded, fun typedef_type_of/1)
    },
    Ctx =
        lists:foldl(
            fun(L, C) ->
                C1 = C#ctx{module = L#tg_loaded.name, file = L#tg_loaded.path},
                {Module, C2} = analyze_module(L, C1),
                %% Publish the finished module for cross-module references
                %% (extends into an include, shared constants) made while
                %% analyzing later modules.
                C2#ctx{analyzed = (C2#ctx.analyzed)#{L#tg_loaded.name => Module}}
            end,
            Ctx1,
            lists:reverse(Loaded)
        ),
    case Ctx#ctx.errors of
        [] ->
            Modules = [maps:get(L#tg_loaded.name, Ctx#ctx.analyzed) || L <- Loaded],
            {ok, #tg_model{modules = Modules}};
        Errors ->
            {error, lists:reverse(Errors)}
    end.

%%--------------------------------------------------------------------
%% Whole-unit indexes (one entry per loaded module)
%%--------------------------------------------------------------------

-spec index_defs([#tg_loaded{}], fun((ast_node()) -> V | skip)) -> #{binary() => #{binary() => V}}.
index_defs(Loaded, Extract) ->
    #{L#tg_loaded.name => local_defs(L, Extract) || L <- Loaded}.

%% The enum member index carries every member as {declared, surfaced}
%% — the declared name validates IDL references (`Direction.NEXT'),
%% the surfaced name carries the effective erl.enum_case so resolved
%% constants and defaults come out in the casing the generated atoms
%% will use.

-spec index_enum_members([#tg_loaded{}], term()) -> #{}.
index_enum_members(Loaded, Opts) ->
    #{
        L#tg_loaded.name =>
            local_defs(L, fun(N) -> enum_members_of(N, L, Opts) end)
     || L <- Loaded
    }.

-spec local_defs(#tg_loaded{}, fun((ast_node()) -> V | skip)) -> #{binary() => V}.
local_defs(Loaded, Extract) ->
    lists:foldl(
        fun(Node, Acc) ->
            case Extract(Node) of
                skip ->
                    Acc;
                Value ->
                    Name = element(2, Node#thrift_generator_node.payload),
                    Acc#{Name => Value}
            end
        end,
        #{},
        definitions(Loaded)
    ).

-spec definitions(#tg_loaded{}) -> [ast_node()].
definitions(Loaded) ->
    (Loaded#tg_loaded.doc#thrift_generator_node.payload)#thrift_generator_document.definitions.

-spec def_kind(ast_node()) -> def_kind() | skip.
def_kind(Node) ->
    case Node#thrift_generator_node.type_module of
        thrift_generator_struct -> struct;
        thrift_generator_union -> union;
        thrift_generator_exception -> exception;
        thrift_generator_enum -> enum;
        thrift_generator_typedef -> typedef;
        thrift_generator_constant -> const;
        thrift_generator_service -> service;
        _ -> skip
    end.

-spec const_value_of(ast_node()) -> const_value() | skip.
const_value_of(#thrift_generator_node{payload = #thrift_generator_constant{value = V}}) -> V;
const_value_of(_) -> skip.

-spec enum_members_of(ast_node(), #tg_loaded{}, term()) -> [{binary(), binary()}] | skip.
enum_members_of(
    #thrift_generator_node{payload = #thrift_generator_enum{values = Values}} = Node, Loaded, Opts
) ->
    Case = effective_enum_case(Node, Loaded, Opts),
    [{Name, enum_member_case(Name, Case)} || {Name, _, _, _} <- Values];
enum_members_of(_, _, _) ->
    skip.

%% The member atom casing of one enum: the erl.enum_case annotation on
%% the enum itself, else the defining file's namespace default, else
%% the invocation-wide option. Unknown annotation values answer
%% `undefined` here — analyze_enum reports the error; the index falls
%% back to the invocation default so resolution keeps a total answer.

-spec effective_enum_case(ast_node(), #tg_loaded{}, term()) -> preserve | lower.
effective_enum_case(Node, Loaded, Opts) ->
    Erl = Node#thrift_generator_node.annotations,
    case maps:get(enum_case, Erl, undefined) of
        <<"preserve">> ->
            preserve;
        <<"lower">> ->
            lower;
        undefined ->
            case namespace_enum_case_annotation(Loaded) of
                <<"preserve">> -> preserve;
                <<"lower">> -> lower;
                _ -> invocation_enum_case(Opts)
            end;
        _ ->
            invocation_enum_case(Opts)
    end.

-spec invocation_enum_case(term()) -> preserve | lower.
invocation_enum_case(Opts) ->
    maps:get(enum_case, Opts, preserve).

%% The namespace header's erl.enum_case (the erl scope wins over the
%% wildcard one, as the loader picks for the other axes).

-spec namespace_enum_case_annotation(#tg_loaded{}) -> binary() | undefined.
namespace_enum_case_annotation(Loaded) ->
    Headers = (Loaded#tg_loaded.doc#thrift_generator_node.payload)#thrift_generator_document.headers,
    case namespace_annotation(Headers, <<"erl">>, enum_case) of
        undefined ->
            case namespace_annotation(Headers, <<"*">>, enum_case) of
                {_, Value} -> Value;
                undefined -> undefined
            end;
        {_, Value} ->
            Value
    end.

-spec enum_member_case(binary(), preserve | lower) -> binary().
enum_member_case(Name, preserve) ->
    Name;
enum_member_case(Name, lower) ->
    list_to_binary(string:lowercase(binary_to_list(Name))).

-spec typedef_type_of(ast_node()) -> thrift_type() | skip.
typedef_type_of(#thrift_generator_node{payload = #thrift_generator_typedef{type = T}}) -> T;
typedef_type_of(_) -> skip.

%% The typedef index serves the module itself and the modules analyzed
%% after it: once a module's typedefs are resolved, its index entry holds
%% the resolved bodies, so constant checking and throws validation follow
%% typedef chains through resolved references instead of resolving the
%% original spellings again. Modules not analyzed yet (the root, from its
%% includes' point of view — an include may reference the root's
%% definitions by module key) keep their parsed bodies;
%% typedef_body/3 normalizes those on demand in the OWNING module's
%% context.

-spec publish_typedefs([#tg_typedef{}], #ctx{}) -> #ctx{}.
publish_typedefs(Typedefs, Ctx) ->
    Resolved = #{T#tg_typedef.name => T#tg_typedef.type || T <- Typedefs},
    Ctx#ctx{all_typedefs = (Ctx#ctx.all_typedefs)#{Ctx#ctx.module => Resolved}}.

%% One typedef body from the index, normalized for chain following:
%% entries of an already analyzed module are resolved, entries of a
%% module not analyzed yet are parsed bodies and resolve on demand — in
%% the OWNING module's context, where the body's plain names live, never
%% in the consuming module's. Answers `error` when the name is not a
%% typedef of the module at all.

-spec typedef_body(binary(), binary(), #ctx{}) -> thrift_type() | resolved_thrift_type() | error.
typedef_body(Module, Name, Ctx) ->
    case maps:get(Module, Ctx#ctx.all_typedefs, #{}) of
        #{Name := Body} ->
            resolve_model_type(Body, Ctx#ctx{module = Module});
        _ ->
            error
    end.

%%--------------------------------------------------------------------
%% Module analysis
%%--------------------------------------------------------------------

-spec analyze_module(#tg_loaded{}, #ctx{}) -> {#tg_module{}, #ctx{}}.
analyze_module(Loaded, Ctx00) ->
    Ctx0 = namespace_enum_case_default(
        Loaded, namespace_union_default(Loaded, namespace_set_default(Loaded, Ctx00))
    ),
    Defs = definitions(Loaded),
    Ctx1 = check_duplicates(Defs, Ctx0),
    {Structs, Ctx2} = lists:foldl(fun analyze_struct/2, {[], Ctx1}, Defs),
    {Enums, Ctx3} = lists:foldl(fun analyze_enum/2, {[], Ctx2}, Defs),
    {Typedefs, Ctx4} = lists:foldl(fun analyze_typedef/2, {[], Ctx3}, Defs),
    Ctx4b = publish_typedefs(Typedefs, Ctx4),
    {Consts, Ctx5} = lists:foldl(fun analyze_const/2, {[], Ctx4b}, Defs),
    {Services, Ctx6} = analyze_services(Defs, Ctx5),
    Ctx7 = check_typedef_cycles(Typedefs, Ctx6),
    Module =
        #tg_module{
            name = Loaded#tg_loaded.name,
            prefix = Loaded#tg_loaded.prefix,
            path = Loaded#tg_loaded.path,
            structs = lists:reverse(Structs),
            enums = lists:reverse(Enums),
            typedefs = lists:reverse(Typedefs),
            consts = lists:reverse(Consts),
            services = lists:reverse(Services)
        },
    {Module, check_generated_names(Module, Ctx7)}.

%% The emitter derives function and record names by flattening
%% (lowercasing) definition names; two definitions that flatten to the
%% same generated name would produce a duplicate — reject at analysis
%% time with a readable error instead of a compiler crash later.

-spec check_generated_names(#tg_module{}, #ctx{}) -> #ctx{}.
check_generated_names(Module, Ctx) ->
    StructTags = [{thrift_generator_names:snake(S#tg_struct.name), S#tg_struct.line} || S <- Module#tg_module.structs],
    EnumPrefixes = [{thrift_generator_names:snake(E#tg_enum.name), E#tg_enum.line} || E <- Module#tg_module.enums],
    Ctx1 = check_flat_clashes(StructTags, "record tag", Ctx),
    Ctx2 = check_flat_clashes(EnumPrefixes, "enum helper prefix", Ctx1),
    %% Sum-union field atoms are NOT checked for cross-union clashes:
    %% sharing a field name across unions is legal and common Thrift
    %% (per-resource result unions), and the type-first facade resolves
    %% every conversion through the explicit union type atom, so a
    %% shared field atom is unambiguous.
    check_const_clashes(Module, Ctx2).

-spec check_flat_clashes([{binary(), loc()}], string(), #ctx{}) -> #ctx{}.
check_flat_clashes(Pairs, What, Ctx) ->
    ByName = maps:groups_from_list(fun({N, _}) -> N end, fun({_N, L}) -> L end, Pairs),
    maps:fold(
        fun
            (Name, Locs, C) when length(Locs) > 1 ->
                [First, _Second | _] = lists:sort(Locs),
                err(First, "duplicate ~ts ~ts", [What, Name], C);
            (_Name, _Lines, C) ->
                C
        end,
        Ctx,
        ByName
    ).

%% Constant functions live in one namespace with the generated enum
%% helpers: a constant named like an enum helper would shadow it.
%% The old per-struct codec wrappers and the tag index are gone, and the
%% schema facade functions carry arities 1–3 where constants are arity
%% 0, so the facade names need no reservation.

-spec check_const_clashes(#tg_module{}, #ctx{}) -> #ctx{}.
check_const_clashes(Module, Ctx) ->
    Generated =
        [
            <<(thrift_generator_names:snake(E#tg_enum.name))/binary, Suffix/binary>>
         || E <- Module#tg_module.enums,
            Suffix <- [<<"_to_int">>, <<"_from_int">>]
        ],
    lists:foldl(
        fun(C, C0) ->
            Snake = thrift_generator_names:snake(C#tg_const.name),
            case lists:member(Snake, Generated) of
                true ->
                    err(
                        {C#tg_const.line, C#tg_const.col},
                        "constant ~ts collides with a generated function name",
                        [C#tg_const.name],
                        C0
                    );
                false ->
                    C0
            end
        end,
        Ctx,
        Module#tg_module.consts
    ).

%% Duplicate definition names within one module are rejected whatever
%% kinds are involved (a const colliding with a struct is a clash).

-spec check_duplicates([ast_node()], #ctx{}) -> #ctx{}.
check_duplicates(Defs, Ctx) ->
    Names = [element(2, N#thrift_generator_node.payload) || N <- Defs],
    Duplicates = [Name || Name <- lists:usort(Names), count(Name, Names) > 1],
    lists:foldl(
        fun(Name, C) ->
            [Node | _] = [N || N <- Defs, element(2, N#thrift_generator_node.payload) =:= Name],
            err(loc(Node), "duplicate definition of ~ts", [Name], C)
        end,
        Ctx,
        Duplicates
    ).

-spec count(binary(), [binary()]) -> non_neg_integer().
count(Name, Names) ->
    length([N || N <- Names, N =:= Name]).

%% -- structs, unions, exceptions -------------------------------------
%% The three payload records share layout: element 2 is the name,
%% element 3 the field list.

-spec analyze_struct(ast_node(), {[#tg_struct{}], #ctx{}}) -> {[#tg_struct{}], #ctx{}}.
analyze_struct(Node, {Acc, Ctx}) ->
    case Node#thrift_generator_node.type_module of
        thrift_generator_struct -> build_struct(Node, struct, Acc, Ctx);
        thrift_generator_union -> build_struct(Node, union, Acc, Ctx);
        thrift_generator_exception -> build_struct(Node, exception, Acc, Ctx);
        _ -> {Acc, Ctx}
    end.

-spec build_struct(ast_node(), struct | union | exception, [#tg_struct{}], #ctx{}) ->
    {[#tg_struct{}], #ctx{}}.
build_struct(Node, Kind, Acc, Ctx0) ->
    %% struct, union and exception share the payload shape but arrive
    %% as three distinct records; named reads keep the fields visible
    %% to tooling
    {Name, FieldsRaw} =
        case Node#thrift_generator_node.payload of
            #thrift_generator_struct{name = N, fields = F} -> {N, F};
            #thrift_generator_union{name = N, fields = F} -> {N, F};
            #thrift_generator_exception{name = N, fields = F} -> {N, F}
        end,
    Line = Node#thrift_generator_node.line,
    {Fields, Ctx} = analyze_fields(FieldsRaw, Kind, Ctx0),
    Erl = struct_type_default(Kind, union_default_annotation(Node, Kind, Ctx), Ctx),
    Struct =
        #tg_struct{
            kind = Kind,
            name = Name,
            fields = Fields,
            erl = Erl,
            doc = Node#thrift_generator_node.doc,
            line = Line,
            col = Node#thrift_generator_node.col
        },
    Ctx1 = check_struct_annotations(Struct, Ctx),
    {[Struct | Acc], Ctx1}.

%% The file-wide union representation (the namespace header's
%% erl.union_type) is materialized onto every union without an explicit
%% annotation, so the emitter keeps reading the plain annotation.

-spec union_default_annotation(ast_node(), struct | union | exception, #ctx{}) -> erl_annotations().
union_default_annotation(Node, Kind, Ctx) ->
    Erl = Node#thrift_generator_node.annotations,
    case Kind =:= union andalso Ctx#ctx.union_default =:= sum andalso not maps:is_key(union_type, Erl) of
        true -> Erl#{union_type => <<"sum">>};
        false -> Erl
    end.

%% The invocation-wide representation (--repr) materializes onto every
%% struct and exception without an explicit annotation, so the emitter
%% keeps reading the plain annotation; `record' injects nothing — the
%% annotation-free default stays the tuple record. Unions keep their own
%% axis (erl.union_type) and never take this injection.

-spec struct_type_default(struct | union | exception, erl_annotations(), #ctx{}) ->
    erl_annotations().
struct_type_default(union, Erl, _Ctx) ->
    Erl;
struct_type_default(_Kind, Erl, Ctx) ->
    case Ctx#ctx.repr_default of
        record ->
            Erl;
        Repr when Repr =:= map; Repr =:= native ->
            case maps:is_key(struct_type, Erl) of
                true -> Erl;
                false -> Erl#{struct_type => atom_to_binary(Repr, utf8)}
            end
    end.

%% The erl.* struct annotations drive the representation axis in the
%% generated code; an unrecognized value would silently change meaning,
%% so analysis rejects it. erl.union_type is a union-only annotation.

-spec union_type_kind(#tg_struct{}, #ctx{}) -> #ctx{}.
union_type_kind(#tg_struct{kind = union}, Ctx) ->
    Ctx;
union_type_kind(S, Ctx) ->
    err({S#tg_struct.line, S#tg_struct.col}, "erl.union_type belongs on a union", [], Ctx).

-spec check_struct_annotations(#tg_struct{}, #ctx{}) -> #ctx{}.
check_struct_annotations(S, Ctx0) ->
    Erl = S#tg_struct.erl,
    Ctx1 =
        case maps:get(struct_type, Erl, undefined) of
            undefined -> Ctx0;
            <<"map">> -> Ctx0;
            <<"record">> -> Ctx0;
            <<"native">> -> Ctx0;
            Value -> err({S#tg_struct.line, S#tg_struct.col}, "unknown erl.struct_type ~ts", [Value], Ctx0)
        end,
    Ctx2 =
        case maps:get(union_type, Erl, undefined) of
            undefined ->
                Ctx1;
            UnionType when UnionType =:= <<"sum">>; UnionType =:= <<"record">> ->
                union_type_kind(S, Ctx1);
            UnionType ->
                err(
                    {S#tg_struct.line, S#tg_struct.col},
                    "unknown erl.union_type ~ts (expected \"record\" or \"sum\")",
                    [UnionType],
                    Ctx1
                )
        end,
    Ctx3 =
        case maps:get('struct_type.map.key_type', Erl, undefined) of
            undefined ->
                Ctx2;
            KeyType when KeyType =:= <<"atom">>; KeyType =:= <<"binary">> ->
                case maps:get(struct_type, Erl, undefined) of
                    <<"map">> ->
                        Ctx2;
                    _ ->
                        err(
                            {S#tg_struct.line, S#tg_struct.col},
                            "erl.struct_type.map.key_type requires erl.struct_type = \"map\"",
                            [],
                            Ctx2
                        )
                end;
            KeyType ->
                err({S#tg_struct.line, S#tg_struct.col}, "unknown erl.struct_type.map.key_type ~ts", [KeyType], Ctx2)
        end,
    check_record_name(S, Ctx3).

%% The erl.record_name annotation names the record tag in full (no
%% namespace prefix is applied). It only means something where a record
%% exists: a sum union carries field atoms and a native struct has no
%% declaration at all, so both combinations are rejected.

-spec check_record_name(#tg_struct{}, #ctx{}) -> #ctx{}.
check_record_name(S, Ctx0) ->
    Loc = {S#tg_struct.line, S#tg_struct.col},
    case maps:get(record_name, S#tg_struct.erl, undefined) of
        undefined ->
            Ctx0;
        Name when is_binary(Name), Name =/= <<>> ->
            case
                {
                    S#tg_struct.kind,
                    maps:get(struct_type, S#tg_struct.erl, undefined),
                    maps:get(union_type, S#tg_struct.erl, undefined)
                }
            of
                {union, _, <<"sum">>} ->
                    err(Loc, "erl.record_name requires a record representation: a sum union has no record", [], Ctx0);
                {_, <<"native">>, _} ->
                    err(
                        Loc,
                        "erl.record_name requires a record representation: native structs mint runtime records",
                        [],
                        Ctx0
                    );
                _ ->
                    Ctx0
            end;
        Name ->
            err(Loc, "unknown erl.record_name ~tp (expected a non-empty string)", [Name], Ctx0)
    end.

%% Field conversion shared by structs/unions/exceptions and function
%% parameters/throws. Thrift legacy rule: fields without an explicit id
%% get negative ids (-1, -2, ...) in declaration order; existing ids
%% are never renumbered.

-spec analyze_fields([ast_node()], struct | union | exception, #ctx{}) ->
    {[#tg_field{}], #ctx{}}.
analyze_fields(FieldNodes, Kind, Ctx) ->
    analyze_fields(FieldNodes, Kind, 1, #{}, [], Ctx).

-spec analyze_fields(
    [ast_node()],
    struct | union | exception,
    pos_integer(),
    #{integer() => binary()},
    [#tg_field{}],
    #ctx{}
) -> {[#tg_field{}], #ctx{}}.
analyze_fields([], _Kind, _NextImplicit, _Seen, Acc, Ctx) ->
    {lists:reverse(Acc), Ctx};
analyze_fields([FieldNode | Rest], Kind, NextImplicit, Seen, Acc, Ctx0) ->
    #thrift_generator_field{
        id = RawId,
        required = Required,
        type = Type,
        name = FieldName,
        default = Default
    } = FieldNode#thrift_generator_node.payload,
    Loc = loc(FieldNode),
    {Id, Next} =
        case RawId of
            undefined ->
                {-NextImplicit, NextImplicit + 1};
            Explicit ->
                {Explicit, NextImplicit}
        end,
    Ctx1 =
        case Seen of
            #{Id := Other} ->
                err(Loc, "duplicate field id ~b (already used by ~ts)", [Id, Other], Ctx0);
            _ ->
                Ctx0
        end,
    Ctx2 =
        case {Kind, Required} of
            {union, required} ->
                err(Loc, "union field ~ts must be optional", [FieldName], Ctx1);
            _ ->
                Ctx1
        end,
    Ctx3 = validate_type(Type, Loc, Ctx2),
    Type1 = apply_set_default(Type, Ctx3),
    Ctx4 = reject_misplaced_set_impl(FieldNode#thrift_generator_node.annotations, Loc, Ctx3),
    {DefaultResolved, Ctx5} =
        case Default of
            undefined ->
                {undefined, Ctx4};
            _ ->
                case resolve_value(Default, #{}, Ctx4) of
                    {ok, Resolved} ->
                        {Resolved, Ctx4};
                    {error, Reason} ->
                        {undefined, err(Loc, "unresolved default value: ~ts", [format("~tp", [Reason])], Ctx4)}
                end
        end,
    Field =
        #tg_field{
            id = Id,
            required = Required,
            type = resolve_model_type(Type1, Ctx3),
            name = FieldName,
            default = DefaultResolved,
            doc = FieldNode#thrift_generator_node.doc
        },
    analyze_fields(Rest, Kind, Next, Seen#{Id => FieldName}, [Field | Acc], Ctx5).

%% -- enums -----------------------------------------------------------

-spec analyze_enum(ast_node(), {[#tg_enum{}], #ctx{}}) -> {[#tg_enum{}], #ctx{}}.
analyze_enum(Node, {Acc, Ctx}) ->
    case Node#thrift_generator_node.type_module of
        thrift_generator_enum ->
            #thrift_generator_enum{name = Name, values = Raw} = Node#thrift_generator_node.payload,
            Loc = loc(Node),
            {Pairs, Ctx1} = number_enum_values(Raw, Loc, -1, #{}, #{}, [], Ctx),
            {EnumCase, Ctx2} = enum_case_annotation(Node, Ctx1),
            Ctx3 = check_surfaced_enum_members(Name, Raw, EnumCase, Loc, Ctx2),
            Enum =
                #tg_enum{
                    name = Name,
                    values = lists:reverse(Pairs),
                    erl = #{enum_case => atom_to_binary(EnumCase, utf8)},
                    doc = Node#thrift_generator_node.doc,
                    line = Node#thrift_generator_node.line,
                    col = Node#thrift_generator_node.col
                },
            {[Enum | Acc], Ctx3};
        _ ->
            {Acc, Ctx}
    end.

%% Two members of one enum may surface to the same atom under the
%% effective casing (X and x under lower): enum_to_int could not tell
%% them apart and the type alias would be lying, so the pair is
%% rejected. Members of different enums may share an atom freely.

-spec check_surfaced_enum_members(binary(), [enum_value()], preserve | lower, loc(), #ctx{}) -> #ctx{}.
check_surfaced_enum_members(Name, Raw, Case, Loc, Ctx0) ->
    Surfaced = [{Declared, enum_member_case(Declared, Case)} || {Declared, _, _, _} <- Raw],
    Groups = lists:foldl(
        fun({Declared, SurfacedName}, Acc) ->
            maps:update_with(SurfacedName, fun(Names) -> Names ++ [Declared] end, [Declared], Acc)
        end,
        #{},
        Surfaced
    ),
    Collisions = [
        {SurfacedName, Declared}
     || {SurfacedName, Declared} <- maps:to_list(Groups), length(Declared) > 1
    ],
    lists:foldl(
        fun({SurfacedName, [First, Second | _]}, C) ->
            err(
                Loc,
                "enum ~ts members ~ts and ~ts both surface to ~ts under erl.enum_case = ~ts",
                [Name, First, Second, SurfacedName, atom_to_binary(Case, utf8)],
                C
            )
        end,
        Ctx0,
        Collisions
    ).

%% The effective erl.enum_case of one enum: the per-enum annotation
%% wins; an unknown value is a semantic error, mirroring erl.set.

-spec enum_case_annotation(ast_node(), #ctx{}) -> {preserve | lower, #ctx{}}.
enum_case_annotation(Node, Ctx0) ->
    Erl = Node#thrift_generator_node.annotations,
    case maps:get(enum_case, Erl, undefined) of
        undefined ->
            {Ctx0#ctx.enum_case_default, Ctx0};
        <<"preserve">> ->
            {preserve, Ctx0};
        <<"lower">> ->
            {lower, Ctx0};
        Value ->
            {
                Ctx0#ctx.enum_case_default,
                err(
                    loc(Node),
                    "unknown erl.enum_case ~ts (expected \"preserve\" or \"lower\")",
                    [Value],
                    Ctx0
                )
            }
    end.

-spec number_enum_values(
    [enum_value()],
    loc(),
    integer(),
    #{binary() => true},
    #{integer() => binary()},
    [{integer(), binary()}],
    #ctx{}
) -> {[{integer(), binary()}], #ctx{}}.
number_enum_values([], _Loc, _Prev, _Names, _Values, Acc, Ctx) ->
    {Acc, Ctx};
number_enum_values([{Name, RawValue, _Ann, _Doc} | Rest], Loc, Prev, Names, Values, Acc, Ctx0) ->
    Ctx1 =
        case Names of
            #{Name := true} ->
                err(Loc, "duplicate enum member ~ts", [Name], Ctx0);
            _ ->
                Ctx0
        end,
    Value =
        case RawValue of
            undefined ->
                Prev + 1;
            Explicit ->
                Explicit
        end,
    Ctx =
        case Values of
            #{Value := Other} ->
                err(
                    Loc,
                    "duplicate enum value ~b for member ~ts (already used by ~ts)",
                    [Value, Name, Other],
                    Ctx1
                );
            _ ->
                Ctx1
        end,
    number_enum_values(
        Rest, Loc, Value, Names#{Name => true}, Values#{Value => Name}, [{Value, Name} | Acc], Ctx
    ).

%% -- typedefs --------------------------------------------------------

-spec analyze_typedef(ast_node(), {[#tg_typedef{}], #ctx{}}) -> {[#tg_typedef{}], #ctx{}}.
analyze_typedef(Node, {Acc, Ctx}) ->
    case Node#thrift_generator_node.type_module of
        thrift_generator_typedef ->
            #thrift_generator_typedef{name = Name, type = Type} = Node#thrift_generator_node.payload,
            Loc = loc(Node),
            Ctx1 = validate_type(Type, Loc, Ctx),
            Ctx2 = reject_misplaced_set_impl(Node#thrift_generator_node.annotations, Loc, Ctx1),
            Typedef =
                #tg_typedef{
                    name = Name,
                    type = resolve_model_type(apply_set_default(Type, Ctx1), Ctx1),
                    erl = typedef_default_annotation(Node#thrift_generator_node.annotations, Ctx2),
                    doc = Node#thrift_generator_node.doc,
                    line = Node#thrift_generator_node.line,
                    col = Node#thrift_generator_node.col
                },
            {[Typedef | Acc], Ctx2};
        _ ->
            {Acc, Ctx}
    end.

%% The invocation-wide typedef flavor (the generator's --typedef-type)
%% is materialized onto every typedef without an explicit erl.type
%% annotation, so the emitter keeps reading the plain annotation;
%% `alias' injects nothing — the annotation-free default stays the
%% plain alias.

-spec typedef_default_annotation(erl_annotations(), #ctx{}) -> erl_annotations().
typedef_default_annotation(Ann, #ctx{typedef_default = alias}) ->
    Ann;
typedef_default_annotation(Ann, #ctx{typedef_default = nominal}) ->
    case maps:is_key(type, Ann) of
        true -> Ann;
        false -> Ann#{type => <<"nominal">>}
    end.

%% Only pure local typedef-to-typedef chains can cycle: includes are
%% acyclic and recursion through structs is legal Thrift.

-spec check_typedef_cycles([#tg_typedef{}], #ctx{}) -> #ctx{}.
check_typedef_cycles(Typedefs, Ctx) ->
    LocalTypedefs = #{T#tg_typedef.name => T || T <- Typedefs},
    lists:foldl(
        fun(T, C) ->
            visit_typedef(T#tg_typedef.name, {T#tg_typedef.line, T#tg_typedef.col}, LocalTypedefs, #{}, C)
        end,
        Ctx,
        Typedefs
    ).

-spec visit_typedef(
    binary(), loc(), #{binary() => #tg_typedef{}}, #{binary() => true}, #ctx{}
) -> #ctx{}.
visit_typedef(Name, Loc, LocalTypedefs, Visiting, Ctx) ->
    case Visiting of
        #{Name := true} ->
            err(Loc, "typedef cycle through ~ts", [Name], Ctx);
        _ ->
            case LocalTypedefs of
                #{Name := #tg_typedef{type = Type}} ->
                    case typedef_chain_target(Type, Ctx#ctx.module, LocalTypedefs) of
                        {ok, Target} ->
                            visit_typedef(Target, Loc, LocalTypedefs, Visiting#{Name => true}, Ctx);
                        error ->
                            Ctx
                    end;
                _ ->
                    Ctx
            end
    end.

%% The next link of a local typedef chain: a resolved reference counts
%% only when it points back into the module being checked; anything else
%% (base types, containers, cross-module references) ends the walk —
%% includes are acyclic, so cycles can only form locally. Unresolvable
%% references keep their raw spelling after a failed analysis, and a name
%% that failed to resolve is never one of the module's typedefs, so the
%% walk ends there exactly as it does for any non-reference body.

-spec typedef_chain_target(resolved_thrift_type(), binary(), #{binary() => #tg_typedef{}}) ->
    {ok, binary()} | error.
typedef_chain_target({resolved_ref, Mod, Target, _}, Mod, LocalTypedefs) ->
    case maps:is_key(Target, LocalTypedefs) of
        true -> {ok, Target};
        false -> error
    end;
typedef_chain_target(_NonRef, _Mod, _LocalTypedefs) ->
    error.

%% -- consts ----------------------------------------------------------

-spec analyze_const(ast_node(), {[#tg_const{}], #ctx{}}) -> {[#tg_const{}], #ctx{}}.
analyze_const(Node, {Acc, Ctx}) ->
    case Node#thrift_generator_node.type_module of
        thrift_generator_constant ->
            #thrift_generator_constant{name = Name, type = Type, value = Value} =
                Node#thrift_generator_node.payload,
            Loc = loc(Node),
            Ctx1 = validate_type(Type, Loc, Ctx),
            case resolve_value(Value, #{}, Ctx1) of
                {ok, Resolved} ->
                    TypeResolved = resolve_model_type(apply_set_default(Type, Ctx1), Ctx1),
                    Const =
                        #tg_const{
                            name = Name,
                            type = TypeResolved,
                            value = Resolved,
                            doc = Node#thrift_generator_node.doc,
                            line = Node#thrift_generator_node.line,
                            col = Node#thrift_generator_node.col
                        },
                    case check_value(TypeResolved, Resolved, Ctx1) of
                        ok ->
                            {[Const | Acc], Ctx1};
                        {error, Msg} ->
                            {[Const | Acc], err(Loc, "constant ~ts: ~ts", [Name, Msg], Ctx1)}
                    end;
                {error, Reason} ->
                    {Acc, err(Loc, "constant ~ts: ~ts", [Name, format("~tp", [Reason])], Ctx1)}
            end;
        _ ->
            {Acc, Ctx}
    end.

%% Shallow type check of the resolved literal against the declared
%% type. Int literals pass for double; list literals pass for set;
%% local typedefs are expanded before matching.

-spec check_value(thrift_type() | resolved_thrift_type(), const_value(), #ctx{}) -> ok | {error, binary()}.
check_value({resolved_ref, Mod, Name, Ann}, Value, Ctx) ->
    case typedef_body(Mod, Name, Ctx) of
        error ->
            check_named_value(Mod, Name, Ann, Value, Ctx);
        Target ->
            check_value(Target, Value, Ctx)
    end;
check_value({ref, Ref, Ann}, Value, Ctx) ->
    %% raw spelling of an unresolved reference (failing models): local
    %% typedefs expand at home, the consuming module being the owner here
    case typedef_body(Ctx#ctx.module, Ref, Ctx) of
        error ->
            check_named_value(Ctx#ctx.module, Ref, Ann, Value, Ctx);
        Target ->
            check_value(Target, Value, Ctx)
    end;
check_value({base, bool, _}, Value, _Ctx) when is_boolean(Value) ->
    ok;
check_value({base, B, _}, Value, _Ctx) when
    is_integer(Value), B =:= i8 orelse B =:= i16 orelse B =:= i32 orelse B =:= i64
->
    case in_range(B, Value) of
        true ->
            ok;
        false ->
            {error, format("integer ~b out of range for ~w", [Value, B])}
    end;
check_value({base, double, _}, Value, _Ctx) when is_number(Value) ->
    ok;
check_value({base, S, _}, Value, _Ctx) when is_binary(Value), S =:= string; S =:= binary ->
    ok;
check_value({base, uuid, _}, Value, _Ctx) when is_binary(Value), byte_size(Value) =:= 16 ->
    ok;
check_value({list, Elem, _}, {list, Items}, Ctx) ->
    check_each(Elem, Items, Ctx);
check_value({set, Elem, _}, {list, Items}, Ctx) ->
    check_each(Elem, Items, Ctx);
check_value({map, KeyType, ValType, _}, {map, Pairs}, Ctx) ->
    case check_each(KeyType, [K || {K, _} <- Pairs], Ctx) of
        ok ->
            check_each(ValType, [V || {_, V} <- Pairs], Ctx);
        KeyError ->
            KeyError
    end;
check_value(Type, Value, _Ctx) ->
    {error, format("value ~tp does not match type ~tw", [Value, Type])}.

%% A named type that is not a (local) typedef: enum members arrive as
%% binaries; struct/union/exception constants as map literals.

-spec check_named_value(binary(), binary(), annotations(), const_value(), #ctx{}) -> ok | {error, binary()}.
check_named_value(Mod, Name, Ann, Value, Ctx) when is_binary(Value) ->
    case enum_members(Mod, Name, Ctx) of
        {ok, Members} ->
            %% Resolved constants and defaults carry the surfaced member
            %% name (post erl.enum_case), so membership checks the same
            %% surfaced set.
            Surfaced = [Surfaced || {_Declared, Surfaced} <- Members],
            case lists:member(Value, Surfaced) of
                true ->
                    ok;
                false ->
                    {error, format("~ts is not a member of enum ~ts", [Value, ref_spelling(Name, Ann)])}
            end;
        error ->
            {error, format("value ~ts does not match non-enum type ~ts", [Value, ref_spelling(Name, Ann)])}
    end;
check_named_value(Mod, Name, Ann, {map, _Pairs}, Ctx) ->
    case maps:get(Mod, Ctx#ctx.all_defs, #{}) of
        #{Name := Kind} when Kind =:= struct; Kind =:= union; Kind =:= exception ->
            ok;
        #{Name := Kind} ->
            {error, format("map literal given for ~ts of kind ~w", [ref_spelling(Name, Ann), Kind])};
        _ ->
            {error, format("unknown type ~ts", [ref_spelling(Name, Ann)])}
    end;
check_named_value(_Mod, Name, Ann, Value, _Ctx) ->
    {error, format("value ~tp does not match type ~ts", [Value, ref_spelling(Name, Ann)])}.

-spec check_each(thrift_type(), [const_value()], #ctx{}) -> ok | {error, binary()}.
check_each(_Type, [], _Ctx) ->
    ok;
check_each(Type, [Value | Rest], Ctx) ->
    case check_value(Type, Value, Ctx) of
        ok ->
            check_each(Type, Rest, Ctx);
        Error ->
            Error
    end.

%% -- services --------------------------------------------------------

-spec analyze_services([ast_node()], #ctx{}) -> {[#tg_service{}], #ctx{}}.
analyze_services(Defs, Ctx) ->
    RawServices = [N || N <- Defs, N#thrift_generator_node.type_module =:= thrift_generator_service],
    ByName = #{service_name(N) => N || N <- RawServices},
    lists:foldl(
        fun(Node, {Acc, C0}) ->
            {Service, C1} = analyze_service(Node, ByName, #{}, C0),
            {[Service | Acc], C1}
        end,
        {[], Ctx},
        RawServices
    ).

-spec service_name(ast_node()) -> binary().
service_name(Node) ->
    (Node#thrift_generator_node.payload)#thrift_generator_service.name.

-spec analyze_service(ast_node(), #{binary() => ast_node()}, #{binary() => true}, #ctx{}) ->
    {#tg_service{}, #ctx{}}.
analyze_service(Node, ByName, InProgress, Ctx0) ->
    #thrift_generator_service{name = Name, extends = Extends, functions = RawFunctions} =
        Node#thrift_generator_node.payload,
    Loc = loc(Node),
    case InProgress of
        #{Name := true} ->
            {empty_service(Name), err(Loc, "service extends cycle through ~ts", [Name], Ctx0)};
        _ ->
            {ParentFunctions, Ctx1} =
                parent_functions(Extends, Loc, ByName, InProgress#{Name => true}, Ctx0),
            {Own, Ctx2} = analyze_functions(RawFunctions, Ctx1),
            {Merged, Ctx3} = merge_functions(ParentFunctions, Own, Loc, Ctx2),
            Service =
                #tg_service{
                    name = Name,
                    functions = Merged,
                    doc = Node#thrift_generator_node.doc,
                    line = Node#thrift_generator_node.line,
                    col = Node#thrift_generator_node.col
                },
            {Service, Ctx3}
    end.

-spec empty_service(binary()) -> #tg_service{}.
empty_service(Name) ->
    #tg_service{name = Name, functions = []}.

-spec parent_functions(
    binary() | undefined,
    loc(),
    #{binary() => ast_node()},
    #{binary() => true},
    #ctx{}
) -> {[#tg_function{}], #ctx{}}.
parent_functions(undefined, _Loc, _ByName, _InProgress, Ctx) ->
    {[], Ctx};
parent_functions(ParentName, Loc, ByName, InProgress, Ctx0) when is_binary(ParentName) ->
    Ctx = validate_type({ref, ParentName, #{}}, Loc, Ctx0),
    case resolve_type_ref(ParentName, Ctx) of
        {ok, {Module, _, service}} when Module =:= Ctx#ctx.module ->
            case ByName of
                #{ParentName := ParentNode} ->
                    {#tg_service{functions = Fns}, C1} =
                        analyze_service(ParentNode, ByName, InProgress, Ctx),
                    {Fns, C1};
                _ ->
                    unknown_service(Loc, ParentName, Ctx)
            end;
        {ok, {Module, LocalName, service}} ->
            included_service_functions(Module, LocalName, Loc, Ctx);
        _ ->
            {[], err(Loc, "~ts is not a service", [ParentName], Ctx)}
    end.

%% An `extends` into an included module: the parent's merged functions
%% come from that module's finished analysis (dependencies are
%% analyzed first).

-spec included_service_functions(binary(), binary(), loc(), #ctx{}) ->
    {[#tg_function{}], #ctx{}}.
included_service_functions(Module, LocalName, Loc, Ctx) ->
    Services =
        case maps:find(Module, Ctx#ctx.analyzed) of
            {ok, #tg_module{services = Found}} -> Found;
            error -> []
        end,
    case [S || S <- Services, S#tg_service.name =:= LocalName] of
        [#tg_service{functions = Fns}] ->
            {Fns, Ctx};
        _ ->
            unknown_service(Loc, LocalName, Ctx)
    end.

%% Both service-resolution paths answer a missing parent the same way:
%% no functions and a located error.

-spec unknown_service(loc(), binary(), #ctx{}) -> {[#tg_function{}], #ctx{}}.
unknown_service(Loc, Name, Ctx) ->
    {[], err(Loc, "unknown service ~ts", [Name], Ctx)}.

-spec merge_functions([#tg_function{}], [#tg_function{}], loc(), #ctx{}) ->
    {[#tg_function{}], #ctx{}}.
merge_functions(Parent, Own, Loc, Ctx0) ->
    ParentNames = [F#tg_function.name || F <- Parent],
    Overridden = [Name || Name <- [F#tg_function.name || F <- Own], lists:member(Name, ParentNames)],
    Ctx =
        case Overridden of
            [] ->
                Ctx0;
            [First | _] ->
                err(Loc, "function ~ts overrides an inherited function", [First], Ctx0)
        end,
    {Parent ++ Own, Ctx}.

-spec analyze_functions([ast_node()], #ctx{}) -> {[#tg_function{}], #ctx{}}.
analyze_functions(Nodes, Ctx) ->
    {Fns, CtxEnd} =
        lists:foldl(
            fun(Node, {Acc, C0}) ->
                #thrift_generator_function{
                    oneway = Oneway,
                    return_type = ReturnType,
                    name = Name,
                    fields = Params,
                    throws = Throws
                } = Node#thrift_generator_node.payload,
                Loc = loc(Node),
                C1 =
                    case {Oneway, ReturnType, Throws} of
                        {true, void, []} ->
                            C0;
                        {true, _, _} ->
                            err(Loc, "oneway function ~ts must return void and throw nothing", [Name], C0);
                        _ ->
                            C0
                    end,
                C2 =
                    case ReturnType of
                        void ->
                            C1;
                        Type ->
                            validate_type(Type, Loc, C1)
                    end,
                {ParamsResolved, C3} = analyze_fields(Params, struct, C2),
                {ThrowsResolved, C4} = analyze_fields(Throws, struct, C3),
                C5 = validate_throws(ThrowsResolved, Loc, C4),
                Function =
                    #tg_function{
                        name = Name,
                        oneway = Oneway,
                        return_type = resolve_model_type(apply_set_default(ReturnType, C1), C1),
                        params = ParamsResolved,
                        throws = ThrowsResolved,
                        doc = Node#thrift_generator_node.doc
                    },
                {[Function | Acc], C5}
            end,
            {[], Ctx},
            Nodes
        ),
    {lists:reverse(Fns), CtxEnd}.

%% Declared throw fields must reference exceptions; the field type is
%% already resolved, so the definition index answers the kind directly and
%% typedef aliases are followed through the resolved typedef index.

-spec validate_throws([#tg_field{}], loc(), #ctx{}) -> #ctx{}.
validate_throws(Fields, Loc, Ctx) ->
    lists:foldl(
        fun
            %% Apache Thrift rejects `required` in a throws clause
            %% (0.18, THRIFT-5669): the flag has no wire meaning there.
            (#tg_field{name = Name, required = required}, C) ->
                err(Loc, "throw field ~ts cannot be required", [Name], C);
            (#tg_field{type = {resolved_ref, Mod, Name, Ann}}, C) ->
                case maps:get(Mod, C#ctx.all_defs, #{}) of
                    #{Name := exception} ->
                        C;
                    #{Name := typedef} ->
                        case typedef_ref_kind(Mod, Name, #{}, C) of
                            {ok, exception} ->
                                C;
                            {ok, not_exception} ->
                                err(
                                    Loc,
                                    "throw field must be an exception, got ~ts",
                                    [ref_spelling(Name, Ann)],
                                    C
                                );
                            error ->
                                C
                        end;
                    #{Name := _Other} ->
                        err(Loc, "throw field must be an exception, got ~ts", [ref_spelling(Name, Ann)], C);
                    _ ->
                        %% unknown type: validate_type reported it already
                        C
                end;
            (_, C) ->
                C
        end,
        Ctx,
        Fields
    ).

%% Throws validation follows typedef aliases to their terminal definition
%% kind. The semantic field keeps the alias; only this check expands it.

-spec typedef_ref_kind(binary(), binary(), #{{binary(), binary()} => true}, #ctx{}) ->
    {ok, exception | not_exception} | error.
typedef_ref_kind(Module, Name, Visited, Ctx) ->
    case Visited of
        #{{Module, Name} := true} ->
            error;
        _ ->
            case typedef_body(Module, Name, Ctx) of
                error ->
                    error;
                Body ->
                    typedef_body_kind(Body, Visited#{{Module, Name} => true}, Ctx)
            end
    end.

-spec typedef_body_kind(thrift_type() | resolved_thrift_type(), #{{binary(), binary()} => true}, #ctx{}) ->
    {ok, exception | not_exception} | error.
typedef_body_kind({resolved_ref, Mod, Name, _}, Visited, Ctx) ->
    case maps:get(Mod, Ctx#ctx.all_defs, #{}) of
        #{Name := exception} ->
            {ok, exception};
        #{Name := typedef} ->
            typedef_ref_kind(Mod, Name, Visited, Ctx);
        #{Name := _Other} ->
            {ok, not_exception};
        _ ->
            error
    end;
typedef_body_kind(_NonRef, _Visited, _Ctx) ->
    {ok, not_exception}.

%% The diagnostic spelling of a resolved reference: the original
%% qualified spelling when there was one, the local name otherwise.

-spec ref_spelling(binary(), annotations()) -> binary().
ref_spelling(Name, Ann) ->
    maps:get(?TG_REF_SOURCE, Ann, Name).

%%--------------------------------------------------------------------
%% Reference resolution and validation
%%--------------------------------------------------------------------

%% Resolves every {ref, Name, Ann} inside a validated type to a
%% {resolved_ref, Module, LocalName, Ann} naming the defining module.
%% Runs after validate_type/3: unresolvable references keep their raw
%% spelling (only successful models guarantee resolved refs), and no new
%% errors are produced here. Qualified spellings survive under
%% ?TG_REF_SOURCE — the emission layer renders them as remote aliases,
%% where plain spellings keep the legacy name-based rendering inherited
%% service functions rely on.

-spec resolve_model_type(thrift_type() | void, #ctx{}) -> resolved_thrift_type() | void.
resolve_model_type({ref, Name, Ann}, Ctx) ->
    case resolve_type_ref(Name, Ctx) of
        {ok, {Module, Local, _Kind}} ->
            {resolved_ref, Module, Local, ref_annotations(Name, Ann)};
        error ->
            {ref, Name, Ann}
    end;
resolve_model_type({list, Elem, Ann}, Ctx) ->
    {list, resolve_model_type(Elem, Ctx), Ann};
resolve_model_type({set, Elem, Ann}, Ctx) ->
    {set, resolve_model_type(Elem, Ctx), Ann};
resolve_model_type({map, Key, Value, Ann}, Ctx) ->
    {map, resolve_model_type(Key, Ctx), resolve_model_type(Value, Ctx), Ann};
resolve_model_type(Type, _Ctx) ->
    Type.

-spec ref_annotations(binary(), annotations()) -> annotations().
ref_annotations(Name, Ann) ->
    case is_local_name(Name) of
        true ->
            Ann;
        false ->
            Ann#{?TG_REF_SOURCE => Name}
    end.

%% Validates every {ref, Name, _} inside a type (recursing through
%% containers) against the local module and every loaded module.

-spec validate_type(thrift_type(), loc(), #ctx{}) -> #ctx{}.
validate_type({ref, Name, _}, Loc, Ctx) ->
    case resolve_type_ref(Name, Ctx) of
        {ok, _} ->
            Ctx;
        error ->
            err(Loc, "unknown type ~ts", [Name], Ctx)
    end;
validate_type({list, Elem, _}, Loc, Ctx) ->
    validate_type(Elem, Loc, Ctx);
validate_type({set, Elem, Ann}, Loc, Ctx) ->
    Ctx1 = validate_set_impl(Ann, Loc, Ctx),
    validate_type(Elem, Loc, Ctx1);
validate_type({map, Key, Value, _}, Loc, Ctx) ->
    validate_type(Key, Loc, validate_type(Value, Loc, Ctx));
validate_type(_Base, _Loc, Ctx) ->
    Ctx.

%% The erl.set annotation picks the in-process set implementation
%% (`sets` v2 or `ordsets`); the wire encoding is unchanged either way.

-spec validate_set_impl(annotations(), loc(), #ctx{}) -> #ctx{}.
validate_set_impl(Ann, Loc, Ctx) ->
    case maps:find(<<"erl.set">>, Ann) of
        error ->
            Ctx;
        {ok, Impl} when Impl =:= <<"sets">>; Impl =:= <<"ordset">> ->
            Ctx;
        {ok, Impl} ->
            err(Loc, "unknown erl.set ~ts (expected \"sets\" or \"ordset\")", [Impl], Ctx)
    end.

%% `erl.set` only works as a type annotation (between the set<...> type
%% and the name); written after the name it would land on the field or
%% typedef node and be silently ignored, so reject it up front.

-spec reject_misplaced_set_impl(erl_annotations(), loc(), #ctx{}) -> #ctx{}.
reject_misplaced_set_impl(Ann, Loc, Ctx) ->
    case maps:is_key(set, Ann) of
        true ->
            err(
                Loc,
                "erl.set belongs between the set<...> type and the name, not after it",
                [],
                Ctx
            );
        false ->
            Ctx
    end.

%% The erl.set annotation on the `namespace erl` (or `*`) header is the
%% file-wide set implementation: every set type of the module without
%% an explicit annotation gets it injected during analysis, so the
%% emitter keeps reading the plain type annotation.

-spec namespace_set_default(#tg_loaded{}, #ctx{}) -> #ctx{}.
namespace_set_default(Loaded, Ctx) ->
    Headers = (Loaded#tg_loaded.doc#thrift_generator_node.payload)#thrift_generator_document.headers,
    namespace_default(Headers, set, fun apply_namespace_set_default/2, Ctx).

%% The erl.union_type annotation on the namespace header is the
%% file-wide union representation ("record", the default, or "sum" —
%% tagged tuples instead of records); explicit per-union annotations
%% win, everything else mirrors erl.set.

-spec namespace_union_default(#tg_loaded{}, #ctx{}) -> #ctx{}.
namespace_union_default(Loaded, Ctx) ->
    Headers = (Loaded#tg_loaded.doc#thrift_generator_node.payload)#thrift_generator_document.headers,
    namespace_default(Headers, union_type, fun apply_namespace_union_default/2, Ctx).

%% The erl.enum_case annotation on the namespace header is the file-wide
%% enum member atom casing ("preserve", the default, or "lower");
%% explicit per-enum annotations win, everything else mirrors erl.set.

-spec namespace_enum_case_default(#tg_loaded{}, #ctx{}) -> #ctx{}.
namespace_enum_case_default(Loaded, Ctx) ->
    Headers = (Loaded#tg_loaded.doc#thrift_generator_node.payload)#thrift_generator_document.headers,
    namespace_default(Headers, enum_case, fun apply_namespace_enum_case/2, Ctx).

-spec apply_namespace_enum_case({ast_node(), binary()}, #ctx{}) -> #ctx{}.
apply_namespace_enum_case({_Node, <<"preserve">>}, Ctx) ->
    Ctx#ctx{enum_case_default = preserve};
apply_namespace_enum_case({_Node, <<"lower">>}, Ctx) ->
    Ctx#ctx{enum_case_default = lower};
apply_namespace_enum_case({Node, Other}, Ctx) ->
    err(
        loc(Node),
        "unknown erl.enum_case ~ts (expected \"preserve\" or \"lower\")",
        [Other],
        Ctx
    ).

%% The file-wide default of one annotation axis on the namespace
%% headers: the erl scope wins over the wildcard one (the same pick the
%% loader applies), the found annotation goes to the axis-specific
%% applier.

-spec namespace_default([ast_node()], atom(), fun(({ast_node(), binary()}, #ctx{}) -> #ctx{}), #ctx{}) ->
    #ctx{}.
namespace_default(Headers, Key, Apply, Ctx) ->
    case namespace_annotation(Headers, <<"erl">>, Key) of
        undefined ->
            case namespace_annotation(Headers, <<"*">>, Key) of
                undefined -> Ctx;
                Found -> Apply(Found, Ctx)
            end;
        Found ->
            Apply(Found, Ctx)
    end.

-spec namespace_annotation([ast_node()], binary(), atom()) -> {ast_node(), binary()} | undefined.
namespace_annotation(Headers, Scope, Key) ->
    Candidates = [
        {Node, maps:get(Key, Node#thrift_generator_node.annotations)}
     || Node <- Headers,
        namespace_scope_is(Node, Scope),
        maps:is_key(Key, Node#thrift_generator_node.annotations)
    ],
    case Candidates of
        [Found | _] -> Found;
        [] -> undefined
    end.

-spec namespace_scope_is(ast_node(), binary()) -> boolean().
namespace_scope_is(Node, Scope) ->
    case Node#thrift_generator_node.payload of
        #thrift_generator_namespace{scope = NamespaceScope} -> NamespaceScope =:= Scope;
        _ -> false
    end.

-spec apply_namespace_set_default({ast_node(), binary()}, #ctx{}) -> #ctx{}.
apply_namespace_set_default({_Node, <<"sets">>}, Ctx) ->
    Ctx#ctx{set_default = sets};
apply_namespace_set_default({_Node, <<"ordset">>}, Ctx) ->
    Ctx#ctx{set_default = ordset};
apply_namespace_set_default({Node, Other}, Ctx) ->
    err(
        loc(Node),
        "unknown erl.set ~ts (expected \"sets\" or \"ordset\")",
        [Other],
        Ctx
    ).

-spec apply_namespace_union_default({ast_node(), binary()}, #ctx{}) -> #ctx{}.
apply_namespace_union_default({_Node, <<"record">>}, Ctx) ->
    Ctx#ctx{union_default = record};
apply_namespace_union_default({_Node, <<"sum">>}, Ctx) ->
    Ctx#ctx{union_default = sum};
apply_namespace_union_default({Node, Other}, Ctx) ->
    err(
        loc(Node),
        "unknown erl.union_type ~ts (expected \"record\" or \"sum\")",
        [Other],
        Ctx
    ).

%% Rewrites every set type without an explicit annotation into the
%% file-wide default; explicit annotations and the no-namespace case
%% leave the type untouched. Container shapes are preserved.

-spec apply_set_default(thrift_type(), #ctx{}) -> thrift_type().
apply_set_default({set, Elem, Ann}, Ctx) ->
    Elem1 = apply_set_default(Elem, Ctx),
    case maps:is_key(<<"erl.set">>, Ann) orelse Ctx#ctx.set_default =:= list of
        true ->
            {set, Elem1, Ann};
        false ->
            {set, Elem1, Ann#{<<"erl.set">> => atom_to_binary(Ctx#ctx.set_default, utf8)}}
    end;
apply_set_default({list, Elem, Ann}, Ctx) ->
    {list, apply_set_default(Elem, Ctx), Ann};
apply_set_default({map, Key, Value, Ann}, Ctx) ->
    {map, apply_set_default(Key, Ctx), apply_set_default(Value, Ctx), Ann};
apply_set_default(Type, _Ctx) ->
    Type.

%% A name without dots resolves locally; a dotted name resolves as
%% Module.Name across every loaded module.

-spec resolve_type_ref(binary(), #ctx{}) -> {ok, def_ref()} | error.
resolve_type_ref(Name, Ctx) ->
    case is_local_name(Name) of
        true ->
            case maps:get(Ctx#ctx.module, Ctx#ctx.all_defs, #{}) of
                #{Name := Kind} -> {ok, {Ctx#ctx.module, Name, Kind}};
                _ -> error
            end;
        false ->
            case
                find_first(
                    fun(Module) -> dotted_ref(Name, Module, Ctx) end,
                    maps:keys(Ctx#ctx.all_defs)
                )
            of
                {ok, _} = Hit ->
                    Hit;
                error ->
                    include_type_ref(Name, Ctx)
            end
    end.

%% The Apache qualification spelling: the qualifier is the included
%% file's base name, which need not match the target file's module name.

-spec include_type_ref(binary(), #ctx{}) -> {ok, def_ref()} | error.
include_type_ref(Name, Ctx) ->
    case split_ref(Name) of
        {Qualifier, Local} -> include_type_ref(Qualifier, Local, Ctx);
        error -> error
    end.

-spec include_type_ref(binary(), binary(), #ctx{}) -> {ok, def_ref()} | error.
include_type_ref(Qualifier, Local, Ctx) ->
    case Ctx#ctx.include_modules of
        #{Qualifier := Module} -> module_ref(Module, Local, Ctx);
        _ -> error
    end.

%% The module index by include base name. Two files sharing a base name
%% (different directories) leave the first module in the index — such a
%% reference is ambiguous in Apache Thrift too, and the full module-key
%% spelling still resolves exactly.

-spec include_module_index([#tg_loaded{}]) -> #{binary() => binary()}.
include_module_index(Loaded) ->
    lists:foldl(
        fun(L, Acc) ->
            Qualifier = thrift_generator_loader:include_qualifier(L#tg_loaded.path),
            case Acc of
                #{Qualifier := _} -> Acc;
                _ -> Acc#{Qualifier => L#tg_loaded.name}
            end
        end,
        #{},
        Loaded
    ).

-spec split_ref(binary()) -> {binary(), binary()} | error.
split_ref(Name) ->
    case binary:split(Name, <<".">>) of
        [Qualifier, Local] -> {Qualifier, Local};
        [Name] -> error
    end.

-spec module_ref(binary(), binary(), #ctx{}) -> {ok, def_ref()} | error.
module_ref(Module, Local, Ctx) ->
    case maps:get(Module, Ctx#ctx.all_defs, #{}) of
        #{Local := Kind} -> {ok, {Module, Local, Kind}};
        _ -> error
    end.

%% Resolves `Name` as `Module.Name`: the part after the prefix must be
%% a definition of the module.
-spec dotted_ref(binary(), binary(), #ctx{}) -> {ok, def_ref()} | error.
dotted_ref(Name, Module, Ctx) ->
    case strip_prefix(Name, Module) of
        error ->
            error;
        Rest ->
            case maps:get(Module, Ctx#ctx.all_defs, #{}) of
                #{Rest := Kind} -> {ok, {Module, Rest, Kind}};
                _ -> error
            end
    end.

-spec enum_members(binary(), binary(), #ctx{}) -> {ok, [{binary(), binary()}]} | error.
enum_members(Module, Name, Ctx) ->
    case maps:get(Module, Ctx#ctx.all_defs, #{}) of
        #{Name := enum} ->
            {ok, maps:get(Name, maps:get(Module, Ctx#ctx.all_enum_members, #{}), [])};
        _ ->
            error
    end.

%% Resolves constant and enum-member references in default values and
%% constants, with cycle protection. Local scope wins over included
%% modules; enum members resolve to their name binary.

-spec resolve_value(const_value(), #{binary() => true}, #ctx{}) ->
    {ok, const_value()} | {error, term()}.
resolve_value({ref, Ref}, Visited, Ctx) ->
    case Visited of
        #{Ref := true} ->
            {error, {reference_cycle, Ref}};
        _ ->
            case resolve_value_ref(Ref, Ctx) of
                {ok, {const, Value}} ->
                    resolve_value(Value, Visited#{Ref => true}, Ctx);
                {ok, {enum_member, Member}} ->
                    {ok, Member};
                error ->
                    {error, {unknown_reference, Ref}}
            end
    end;
resolve_value({list, Items}, Visited, Ctx) ->
    resolve_items(Items, Visited, Ctx, []);
resolve_value({map, Pairs}, Visited, Ctx) ->
    resolve_pairs(Pairs, Visited, Ctx, []);
resolve_value(Literal, _Visited, _Ctx) when
    is_boolean(Literal); is_integer(Literal); is_float(Literal); is_binary(Literal)
->
    {ok, Literal}.

-spec resolve_items([const_value()], #{binary() => true}, #ctx{}, [const_value()]) ->
    {ok, const_value()} | {error, term()}.
resolve_items([], _Visited, _Ctx, Acc) ->
    {ok, {list, lists:reverse(Acc)}};
resolve_items([Item | Rest], Visited, Ctx, Acc) ->
    case resolve_value(Item, Visited, Ctx) of
        {ok, Resolved} ->
            resolve_items(Rest, Visited, Ctx, [Resolved | Acc]);
        Error ->
            Error
    end.

-spec resolve_pairs(
    [{const_value(), const_value()}], #{binary() => true}, #ctx{}, [{const_value(), const_value()}]
) -> {ok, const_value()} | {error, term()}.
resolve_pairs([], _Visited, _Ctx, Acc) ->
    {ok, {map, lists:reverse(Acc)}};
resolve_pairs([{K, V} | Rest], Visited, Ctx, Acc) ->
    maybe
        {ok, KR} ?= resolve_value(K, Visited, Ctx),
        {ok, VR} ?= resolve_value(V, Visited, Ctx),
        resolve_pairs(Rest, Visited, Ctx, [{KR, VR} | Acc])
    end.

%% Reference shapes, tried in order: the whole name in the current
%% module (a constant, or a local Enum.Member), then the same shapes
%% inside any module (shared.CONST, shared.Numberz.ONE).

-spec resolve_value_ref(binary(), #ctx{}) ->
    {ok, {const, const_value()}} | {ok, {enum_member, binary()}} | error.
resolve_value_ref(Ref, Ctx) ->
    case try_const_and_enum(Ref, Ctx#ctx.module, Ctx) of
        {ok, _} = Found ->
            Found;
        error ->
            Others = [M || M <- maps:keys(Ctx#ctx.all_defs), M =/= Ctx#ctx.module],
            case find_first(fun(M) -> strip_value_ref(Ref, M, Ctx) end, Others) of
                {ok, _} = Found ->
                    Found;
                error ->
                    include_value_ref(Ref, Ctx)
            end
    end.

-spec strip_value_ref(binary(), binary(), #ctx{}) ->
    {ok, {const, const_value()}} | {ok, {enum_member, binary()}} | error.
strip_value_ref(Ref, Module, Ctx) ->
    case strip_prefix(Ref, Module) of
        error -> error;
        Name -> try_const_and_enum(Name, Module, Ctx)
    end.

%% The Apache spelling qualifies by the included file's base name, not
%% the module name.

-spec include_value_ref(binary(), #ctx{}) ->
    {ok, {const, const_value()}} | {ok, {enum_member, binary()}} | error.
include_value_ref(Ref, Ctx) ->
    case split_ref(Ref) of
        {Qualifier, Local} -> include_value_ref(Qualifier, Local, Ctx);
        error -> error
    end.

-spec include_value_ref(binary(), binary(), #ctx{}) ->
    {ok, {const, const_value()}} | {ok, {enum_member, binary()}} | error.
include_value_ref(Qualifier, Local, Ctx) ->
    case Ctx#ctx.include_modules of
        #{Qualifier := Module} -> try_const_and_enum(Local, Module, Ctx);
        _ -> error
    end.

-spec try_const_and_enum(binary(), binary(), #ctx{}) ->
    {ok, {const, const_value()}} | {ok, {enum_member, binary()}} | error.
try_const_and_enum(Name, Module, Ctx) ->
    Consts = maps:get(Module, Ctx#ctx.all_const_values, #{}),
    case Consts of
        #{Name := Value} ->
            {ok, {const, Value}};
        _ ->
            try_enum_member(Name, maps:get(Module, Ctx#ctx.all_enum_members, #{}))
    end.

%% `EnumName.Member` in an included module resolves to the member as
%% surfaced (post erl.enum_case) when the enum declares the referenced
%% name.

-spec try_enum_member(binary(), #{binary() := [{binary(), binary()}]}) ->
    {ok, {enum_member, binary()}} | error.
try_enum_member(Name, Enums) ->
    case split_ref(Name) of
        {EnumName, Member} ->
            case Enums of
                #{EnumName := Members} -> member_if_declared(Member, Members);
                _ -> error
            end;
        error ->
            error
    end.

-spec member_if_declared(binary(), [binary()]) -> {ok, {enum_member, binary()}} | error.
member_if_declared(Member, Members) ->
    case lists:keyfind(Member, 1, Members) of
        {Member, Surfaced} -> {ok, {enum_member, Surfaced}};
        false -> error
    end.

%%--------------------------------------------------------------------
%% Small helpers
%%--------------------------------------------------------------------

-spec err(loc(), string(), [term()], #ctx{}) -> #ctx{}.
err(Loc, Format, Args, Ctx) ->
    Message = iolist_to_binary(io_lib:format(Format, Args)),
    Ctx#ctx{errors = [{Ctx#ctx.file, Loc, Message} | Ctx#ctx.errors]}.

%% The location of an AST node as an err/4 position.

-spec loc(ast_node()) -> loc().
loc(#thrift_generator_node{line = Line, col = 0}) -> Line;
loc(#thrift_generator_node{line = Line, col = Col}) -> {Line, Col}.

-spec is_local_name(binary()) -> boolean().
is_local_name(Name) ->
    binary:match(Name, <<".">>) =:= nomatch.

%% Strips `Module.` from `Name`; error when Name does not start with it
%% or nothing follows the prefix.

-spec strip_prefix(binary(), binary()) -> binary() | error.
strip_prefix(Name, Module) ->
    Prefix = <<Module/binary, ".">>,
    Size = byte_size(Prefix),
    case Name of
        <<Prefix:Size/binary, Rest/binary>> when Rest =/= <<>> ->
            Rest;
        _ ->
            error
    end.

%% Applies `Try` to candidates until one returns something other than
%% error; returns {ok, Value} or error.

-spec find_first(fun((binary()) -> {ok, V} | error), [binary()]) -> {ok, V} | error.
find_first(_Try, []) ->
    error;
find_first(Try, [Candidate | Rest]) ->
    case Try(Candidate) of
        error ->
            find_first(Try, Rest);
        {ok, _} = Found ->
            Found
    end.

-spec in_range(i8 | i16 | i32 | i64, integer()) -> boolean().
in_range(i8, V) -> V >= -128 andalso V =< 127;
in_range(i16, V) -> V >= -32768 andalso V =< 32767;
in_range(i32, V) -> V >= -16#80000000 andalso V =< 16#7FFFFFFF;
in_range(i64, V) -> V >= -(1 bsl 63) andalso V =< (1 bsl 63) - 1.

-spec format(string(), [term()]) -> binary().
format(Format, Args) ->
    iolist_to_binary(io_lib:format(Format, Args)).
