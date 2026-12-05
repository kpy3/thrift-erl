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

-module(thrift_generator_emitter_syntax).

-compile({no_auto_import, [is_function/1]}).

-moduledoc """
The source vocabulary the emitters share: module headers, attributes,
comments, function forms, `-doc` attributes, literal terms and the
rendering of a module's items to source text.

Everything here is a raw `erl_parse` abstract form built directly, or a
`{text, _}` source fragment for what has no form at all (comments and
preprocessor directives). `format/1` is the single renderer: forms go
through `erl_pp`, text fragments pass through unchanged. The
expression-level constructors live in `thrift_generator_codec_ast`.
""".

-export([
    abstract/1,
    application/2,
    application/3,
    attribute/2,
    base_erlang_type/1,
    banner_comment/1,
    code_forms/1,
    doc_false_form/0,
    doc_form/2,
    error_term_type/1,
    export_form/1,
    export_type_form/1,
    exports_forms/1,
    expr/1,
    fn_clause/2,
    fn_form/2,
    format/1,
    function_atom/1,
    fun_type/2,
    header/2,
    map_field/2,
    moduledoc_form/1,
    nowarn_missing_spec_form/0,
    nowarn_unused_record_form/0,
    ok_error_type/3,
    raw_type/1,
    remote_type/2,
    section_form/1,
    term_type/0,
    undefined_union/1,
    user_type/1,
    wildcard/0
]).

-export_type([ast/0, item/0, items/0]).

-include("thrift_generator_form.hrl").

%% The line budget of everything the renderer emits, the same as the
%% erlfmt print width of the code around it: erl_pp lays the forms out
%% at this width (its defaults print UTF-8 text as itself in literals —
%% epp:default_encoding() is utf8), and the hand-wrapped `-doc'/
%% `-moduledoc' strings wrap to the same column.

-define(LINE_WIDTH, 120).
-define(PRINT, [{linewidth, ?LINE_WIDTH}]).

-type ast() :: thrift_generator_codec_ast:ast().

%% One entry of a module's item list handed to `format/1`: an abstract
%% form, or a source fragment that has no form (comments, preprocessor
%% directives).

-type item() :: erl_parse:abstract_form() | {text, binary()}.

%% Emitters concatenate their item lists, so a list may nest further
%% lists and empty ones.

-type items() :: [item() | items()].

%%--------------------------------------------------------------------
%% Type nodes
%%--------------------------------------------------------------------

-spec term_type() -> ast().
term_type() ->
    {type, ?ANNO, term, []}.

%% Shared spec vocabulary: `Ok | ErrorArm`, the `{error, term()}` arm,
%% and the record type of a generated record tag.

-spec ok_error_type(erl_anno:anno(), ast(), ast()) -> ast().
ok_error_type(Anno, OkInner, ErrorArm) ->
    {type, Anno, union, [
        {type, Anno, tuple, [{atom, Anno, ok}, OkInner]},
        ErrorArm
    ]}.

-spec error_term_type(erl_anno:anno()) -> ast().
error_term_type(Anno) ->
    {type, Anno, tuple, [{atom, Anno, error}, {type, Anno, term, []}]}.

%% A named type alias reference (`demo_value()'): sum unions surface in
%% generated types as aliases, and specs reference them by name.

-spec user_type(atom()) -> ast().
user_type(Name) ->
    {user_type, ?ANNO, Name, []}.

%% `Type | undefined' — the runtime value of every non-required field
%% may be absent from the wire.

-spec undefined_union(ast()) -> ast().
undefined_union(Type) ->
    Anno = ?ANNO,
    {type, Anno, union, [Type, {atom, Anno, undefined}]}.

-spec base_erlang_type(atom()) -> ast().
base_erlang_type(bool) ->
    raw_type(boolean);
base_erlang_type(B) when B =:= i8; B =:= i16; B =:= i32; B =:= i64 ->
    raw_type(integer);
base_erlang_type(double) ->
    raw_type(float);
base_erlang_type(S) when S =:= string; S =:= binary; S =:= uuid ->
    raw_type(binary).

-spec raw_type(atom()) -> ast().
raw_type(map) ->
    {type, ?ANNO, map, any};
raw_type(Name) ->
    {type, ?ANNO, Name, []}.

-spec remote_type(module(), atom()) -> ast().
remote_type(Module, Name) ->
    Anno = ?ANNO,
    {remote_type, Anno, [{atom, Anno, Module}, {atom, Anno, Name}, []]}.

-spec fun_type([ast()], ast()) -> ast().
fun_type(ParamTypes, RetType) ->
    Anno = ?ANNO,
    {type, Anno, 'fun', [{type, Anno, product, ParamTypes}, RetType]}.

%%--------------------------------------------------------------------
%% Expressions
%%--------------------------------------------------------------------

-spec function_atom(binary()) -> atom().
function_atom(Name) ->
    binary_to_atom(Name, utf8).

%% The catch-all pattern: the variable `_`, not the atom `'_'` (which
%% only matches itself).

-spec wildcard() -> ast().
wildcard() ->
    thrift_generator_codec_ast:v("_").

-spec map_field(atom(), ast()) -> ast().
map_field(Key, Value) ->
    thrift_generator_codec_ast:map_field_assoc(thrift_generator_codec_ast:at(Key), Value).

-spec application(module(), atom(), [ast()]) -> ast().
application(Module, Name, Args) ->
    thrift_generator_codec_ast:remote(Module, Name, Args).

-spec application(atom(), [ast()]) -> ast().
application(Name, Args) ->
    thrift_generator_codec_ast:call_local(Name, Args).

%% Binaries holding printable text print as `<<"text">>' at any depth —
%% byte-list form would swamp the generated descriptors, and the stock
%% `abstract/1' renders nested binaries as byte lists.

-spec abstract(term()) -> ast().
abstract(Term) when is_binary(Term) ->
    case printable(Term) of
        true ->
            {bin, ?ANNO, [
                {bin_element, ?ANNO, {string, ?ANNO, unicode:characters_to_list(Term, utf8)}, default, default}
            ]};
        false ->
            erl_parse:abstract(Term)
    end;
abstract(Term) when is_tuple(Term) ->
    thrift_generator_codec_ast:tuple_t([abstract(Element) || Element <- tuple_to_list(Term)]);
abstract(Term) when is_list(Term) ->
    thrift_generator_codec_ast:list_lit([abstract(Element) || Element <- Term]);
abstract(Term) when is_map(Term) ->
    {map, ?ANNO, [thrift_generator_codec_ast:map_field_assoc(abstract(Key), abstract(Value)) || Key := Value <- Term]};
abstract(Term) ->
    erl_parse:abstract(Term).

%% Printable per the unicode range: UTF-8 text (Cyrillic doc strings,
%% string constants) prints as `<<"текст">>', raw byte strings fall back
%% to the byte-list form.

-spec printable(binary()) -> boolean().
printable(Bin) ->
    case unicode:characters_to_list(Bin, utf8) of
        Chars when is_list(Chars) -> io_lib:printable_unicode_list(Chars);
        _ -> false
    end.

%%--------------------------------------------------------------------
%% Module items
%%--------------------------------------------------------------------

%% The module header: the autogenerated banner (the generator
%% application's version) plus the -module attribute. A plain
%% `Generated from <path>' comment names the source document; generated
%% modules carry no -moduledoc — the path in an attribute gave the
%% parser nothing the comment doesn't.

-spec header(module(), binary()) -> items().
header(ModuleName, SourcePath) ->
    [
        banner_comment(SourcePath),
        {attribute, ?ANNO, module, ModuleName},
        %% Generated code is exempt from the consumer's spec-coverage
        %% policy: projects compiling with warnings_as_errors (and
        %% warn_missing_spec) must be able to drop generated modules in
        %% as-is, and the emitter does not spec every helper.
        nowarn_missing_spec_form()
    ].

%% The banner comment of every generated file (.erl and .hrl alike).

-spec banner_comment(binary()) -> item().
banner_comment(SourcePath) ->
    comment([
        "%%",
        "%% Autogenerated by Thrift Generator (" ++ generator_vsn() ++ ")",
        "%%",
        "%% DO NOT EDIT UNLESS YOU ARE SURE THAT YOU KNOW WHAT YOU ARE DOING",
        "%%",
        "%% Generated from " ++ unicode:characters_to_list(SourcePath) ++ ". Do not edit."
    ]).

%% The version of the running generator application (the escript packs
%% it; tests run inside it).

-spec generator_vsn() -> string().
generator_vsn() ->
    application:load(thrift_generator),
    case application:get_key(thrift_generator, vsn) of
        {ok, Vsn} -> unicode:characters_to_list(Vsn);
        undefined -> "0"
    end.

%% The divider above every generated struct/union/exception/enum block:
%% a source comment naming the IDL construct the following forms were
%% generated from.

-spec section_form(string()) -> item().
section_form(Label) ->
    Line = "---------------------------------------------------------------------",
    comment(["%% " ++ Line, "%% " ++ Label, "%% " ++ Line]).

%% A comment with no form: its lines pass to the source verbatim.

-spec comment([string()]) -> item().
comment(Lines) ->
    {text, unicode:characters_to_binary([[Line, $\n] || Line <- Lines])}.

%% The -moduledoc of a generated module that has something real to say
%% (the service handler/server/client contracts); types modules carry
%% the story in their forms and get none.

-spec moduledoc_form(binary()) -> items().
moduledoc_form(Doc) ->
    [{attribute, ?ANNO, moduledoc, unicode:characters_to_list(Doc)}].

%% `-Name(Payload).' with the payload as the parser would hand it to the
%% compiler: a bare atom for `-module'/`-behaviour', the option list for
%% `-compile', a string or `false' for `-doc'/`-moduledoc', `{F, A}'
%% pairs for the exports.

-spec attribute(atom(), term()) -> item().
attribute(Name, Payload) ->
    {attribute, ?ANNO, Name, Payload}.

-spec nowarn_unused_record_form() -> item().
nowarn_unused_record_form() ->
    attribute(compile, [nowarn_unused_record]).

-spec nowarn_missing_spec_form() -> item().
nowarn_missing_spec_form() ->
    attribute(compile, [nowarn_missing_spec]).

-spec export_form([{atom(), arity()}]) -> item().
export_form(Entries) ->
    attribute(export, Entries).

-spec export_type_form([{atom(), arity()}]) -> item().
export_type_form(Entries) ->
    attribute(export_type, Entries).

%% The forms of one -export() attribute — none when there is nothing to
%% export (an empty attribute is noise).

-spec exports_forms([{atom(), arity()}]) -> items().
exports_forms([]) ->
    [];
exports_forms(Entries) ->
    [export_form(Entries)].

-spec fn_form(atom(), [erl_parse:abstract_clause()]) -> items().
fn_form(Name, Clauses) ->
    [{function, ?ANNO, Name, clause_arity(Clauses), Clauses}].

-spec clause_arity([ast()]) -> arity().
clause_arity([{clause, _Anno, Patterns, _Guards, _Body} | _]) ->
    length(Patterns).

-spec fn_clause([ast()], ast()) -> erl_parse:abstract_clause().
fn_clause(Patterns, Body) ->
    thrift_generator_codec_ast:clause(Patterns, none, [Body]).

%% The -doc attribute of a generated function: the definition's IDL doc
%% comment (when it carries one) followed by the built-in explanation of
%% the generated contract. Docs land in the docs chunk, so shell_docs
%% can explain the generated functions without the consumer reading this
%% emitter. Internal dispatch entries (the direct codecs, the codec
%% indexes, `record_fields/1`) carry `-doc false` instead: they stay
%% exported for the runtime but are hidden from the published docs.

-spec doc_form(binary() | undefined, binary()) -> items().
doc_form(IdlDoc, BuiltIn) ->
    Text =
        case IdlDoc of
            undefined -> BuiltIn;
            Doc -> <<Doc/binary, "\n\n", BuiltIn/binary>>
        end,
    [{attribute, ?ANNO, doc, unicode:characters_to_list(Text)}].

%% The -doc attribute marking a generated function as internal: the
%% function stays exported at the Erlang level (the runtime dispatches
%% through it) but is hidden from shell_docs and ex_doc, which publish
%% the normal and advanced facade instead.

-spec doc_false_form() -> items().
doc_false_form() ->
    [attribute(doc, false)].

%%--------------------------------------------------------------------
%% Rendering
%%--------------------------------------------------------------------

%% Single-line source of an expression, e.g. an hrl macro value: a huge
%% linewidth keeps erl_pp from wrapping, so a `-define' stays on one
%% line.

-spec expr(erl_parse:abstract_expr()) -> string().
expr(Ast) ->
    string:trim(
        lists:flatten(erl_pp:expr(Ast, [{linewidth, 100000}])),
        both,
        "\n"
    ).

%% The forms of a module's item list in shape for `compile:forms`: the
%% list is flat and the text fragments are gone.

-spec code_forms(items()) -> [erl_parse:abstract_form()].
code_forms(Items) ->
    [Form || Form <- flat(Items), not is_text(Form)].

-spec format(items()) -> binary().
format(Items) ->
    unicode:characters_to_binary(render(flat(Items))).

-spec flat(items()) -> [item()].
flat([]) ->
    [];
flat([List | Rest]) when is_list(List) ->
    flat(List ++ Rest);
flat([Item | Rest]) ->
    [Item | flat(Rest)].

%% An empty line separates every item from its neighbours — definitions
%% read as blocks, a comment block stands off the code above and below —
%% except where a form belongs to the one below it (`-spec'/`-callback'
%% contracts, `-doc' attributes) or two comments form one block.

render([]) ->
    [];
render([Item | Rest]) ->
    [source(Item) | render_from(Item, Rest)].

render_from(Prev, [Item | Rest]) ->
    [
        [
            case separated(Item, Prev) of
                true -> "\n";
                false -> ""
            end,
            source(Item)
        ]
        | render_from(Item, Rest)
    ];
render_from(_Prev, []) ->
    [].

separated(Item, Prev) ->
    case {is_comment(Prev), is_comment(Item)} of
        {Same, Same} ->
            not Same andalso not belongs_to_next(Prev) andalso (is_function(Item) orelse contract_or_doc(Item));
        {_, _} ->
            true
    end.

%% A `-spec'/`-callback' contract or a `-doc'/`-moduledoc' comment
%% belongs to the form that follows it.

belongs_to_next(Form) ->
    contract_or_doc(Form).

-spec is_text(item()) -> boolean().
is_text({text, _Text}) ->
    true;
is_text(_) ->
    false.

-spec is_comment(item()) -> boolean().
is_comment({text, <<"%", _/binary>>}) ->
    true;
is_comment(_) ->
    false.

-spec is_function(item()) -> boolean().
is_function({function, _Anno, _Name, _Arity, _Clauses}) ->
    true;
is_function(_) ->
    false.

-spec contract_or_doc(item()) -> boolean().
contract_or_doc({attribute, _Anno, Name, _Payload}) ->
    lists:member(Name, [doc, moduledoc, spec, callback]);
contract_or_doc(_) ->
    false.

-spec source(item()) -> iodata().
source({text, Text}) ->
    Text;
%% `-doc'/`-moduledoc' attributes carry string payloads, and erl_pp
%% lays an over-long string out by cutting it wherever the column runs
%% out — through the middle of `` `start_link/1' ''. Such attributes
%% are rendered by hand instead: words wrapped to the line width, broken
%% only at spaces, one string literal per line.
source({attribute, _Anno, doc, String}) when is_list(String) ->
    [wrap_doc_attribute(doc, String), "\n"];
source({attribute, _Anno, moduledoc, String}) when is_list(String) ->
    [wrap_doc_attribute(moduledoc, String), "\n"];
source(Form) ->
    erl_pp:form(Form, ?PRINT).

wrap_doc_attribute(Name, String) ->
    Head = "-" ++ atom_to_list(Name) ++ "(\"",
    %% continuation lines open with the quote under the first one's
    Cont = lists:duplicate(length(Head) - 1, $\s) ++ "\"",
    %% the last line also closes the literal and the attribute
    Budget = ?LINE_WIDTH - length(Head) - 3,
    [First | Rest] = doc_chunks(String, Budget),
    Lines = [Head ++ First ++ "\"" | [Cont ++ Chunk ++ "\"" || Chunk <- Rest]],
    lists:concat(lists:join("\n", close_attribute(Lines))).

close_attribute([Line]) ->
    [Line ++ ")."];
close_attribute([Line | Rest]) ->
    [Line | close_attribute(Rest)].

%% The chunks of one string literal, wrapped at word boundaries; the
%% literals concatenate back to the original text — a space rides at the
%% end of a chunk broken mid-paragraph, a `\n' escape at the end of a
%% paragraph's last chunk.

doc_chunks(String, Budget) ->
    Paragraphs = [escape_doc(P) || P <- string:split(String, "\n", all)],
    Wrapped = [wrap_words(string:split(P, " ", all), Budget) || P <- Paragraphs],
    lists:append([paragraph_chunks(Chunks, Last) || {Last, Chunks} <- with_last(Wrapped)]).

with_last(Wrapped) ->
    Last = length(Wrapped),
    lists:zip([I =:= Last || I <- lists:seq(1, Last)], Wrapped).

paragraph_chunks([Only], true) ->
    [Only];
paragraph_chunks([Only], false) ->
    [Only ++ "\\n"];
paragraph_chunks(Chunks, Last) ->
    Body = lists:sublist(Chunks, length(Chunks) - 1),
    [Chunk ++ " " || Chunk <- Body] ++ [last_paragraph_chunk(lists:last(Chunks), Last)].

last_paragraph_chunk(Chunk, true) ->
    Chunk;
last_paragraph_chunk(Chunk, false) ->
    Chunk ++ "\\n".

wrap_words(Words, Budget) ->
    {Lines, Current} =
        lists:foldl(
            fun
                (Word, {Acc, []}) ->
                    {Acc, Word};
                (Word, {Acc, Current}) ->
                    case length(Current) + 1 + length(Word) =< Budget of
                        true -> {Acc, Current ++ " " ++ Word};
                        false -> {Acc ++ [Current], Word}
                    end
            end,
            {[], []},
            Words
        ),
    Lines ++ [Current].

escape_doc(String) ->
    [
        case Char of
            $" -> "\\\"";
            $\\ -> "\\\\";
            _ -> Char
        end
     || Char <- String
    ].
