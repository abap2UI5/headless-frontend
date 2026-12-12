"! The view rules of abap2UI5 on view XML - what UI5 refuses or renders
"! wrong at runtime while the backend sees nothing: an empty enum property,
"! handler code that is no framework wire, inputs in row templates, a second
"! timer. check_xml( ) checks one view, check_actions( ) the follow-up
"! actions of one roundtrip, parse_xml( ) hands out the elements. A test that
"! drives an app with z2ui5_cl_frontend_sim asserts
"!
"!     cl_abap_unit_assert=&gt;assert_initial( sim-&gt;check_view( ) ).
"!
"! after each step. Moved out of abap2UI5 (z2ui5_cl_ui5_test=&gt;check_view,
"! never released) - the core keeps no test tooling of its own.
CLASS /z2ui5/cl_frontend_view DEFINITION PUBLIC CREATE PUBLIC.

  PUBLIC SECTION.

    " One element of a view, as parse_xml( ) reads it: the local name and
    " the namespace prefix (`Table`, `table`), the id, the attributes as
    " written (namespace declarations left out), the index of the parent
    " element (0 for the root) and whether it lies in a template that UI5
    " clones per row - below a table:template or rowSettingsTemplate
    " aggregation of sap.ui.table, or a ColumnListItem and what is below it
    TYPES:
      BEGIN OF ty_s_view_attr,
        name  TYPE string,
        value TYPE string,
      END OF ty_s_view_attr.
    TYPES ty_t_view_attr TYPE STANDARD TABLE OF ty_s_view_attr WITH EMPTY KEY.
    TYPES:
      BEGIN OF ty_s_view_node,
        name    TYPE string,
        prefix  TYPE string,
        id      TYPE string,
        parent  TYPE i,
        in_item TYPE abap_bool,
        t_attr  TYPE ty_t_view_attr,
      END OF ty_s_view_node.
    TYPES ty_t_view_node TYPE STANDARD TABLE OF ty_s_view_node WITH EMPTY KEY.

    "! The view rules on one view XML, one line per violation, starting
    "! with the rule:
    "! V1  the XML is well-formed (nothing else is checked when it is not);
    "! V2  an enum property (state, valueState, highlight, type, hAlign,
    "!     priority, design, buttonType, level - not the boolean state of a
    "!     Switch) is never empty: a literal value, or an expression binding
    "!     that ends with a quoted fallback ({= ${/STATE} || 'None' }) - a
    "!     plain binding {/STATE} renders the empty string of an initial
    "!     field, which UI5 refuses;
    "! V3  the arguments of a backend event (.eB( / .eBP( ) are simple: a
    "!     quoted literal, a number, true / false, ${PATH}, or a $event,
    "!     $source or $parameters path down to a value - nothing the
    "!     browser has to evaluate as code;
    "! V10 every part of a handler (split at ;) is a framework wire - .eB(,
    "!     .eBP( or .eF( with an action name - so no raw JavaScript, and no
    "!     script element in the content of a core:HTML;
    "! V11 no interactive control (Input, Button, Select, ...) and no event
    "!     handler in a row template (see ty_s_view_node-in_item); a CheckBox
    "!     with displayOnly="true" and a Link with href are fine.
    "! @parameter xml         | the view XML (a view_display( ), popup, part)
    "! @parameter check_items | abap_false leaves out V11
    CLASS-METHODS check_xml
      IMPORTING
        xml           TYPE clike
        check_items   TYPE abap_bool DEFAULT abap_true
      RETURNING
        VALUE(result) TYPE string_table.

    "! V4 at most one START_TIMER in the follow-up actions of one roundtrip:
    "! the browser runs one timer per app, a second one replaces the first.
    "! @parameter t_action | the names of the follow-up actions, in order
    CLASS-METHODS check_actions
      IMPORTING
        t_action      TYPE string_table
      RETURNING
        VALUE(result) TYPE string_table.

    "! The elements of a view XML in document order. Raises
    "! z2ui5_cx_ui5_util_error when the XML is not well-formed.
    "! @parameter xml | the view XML
    CLASS-METHODS parse_xml
      IMPORTING
        xml           TYPE clike
      RETURNING
        VALUE(result) TYPE ty_t_view_node.

  PROTECTED SECTION.
    " the properties typed with an enum - UI5 refuses the empty string (V2)
    CONSTANTS c_view_enum TYPE string
      VALUE ` state valueState highlight type hAlign priority design buttonType level `.
    " the events of the controls - their value is a handler (V10, V11)
    CONSTANTS c_view_handler TYPE string
      VALUE ` press change liveChange search select selectionChange cellClick submit afterClose beforeClose sort filter rowSelectionChange itemPress close drop rowsUpdated `.
    " the controls a user types into or presses (V11)
    CONSTANTS c_view_input TYPE string
      VALUE ` Input Button Link Select ComboBox MultiComboBox Switch SegmentedButton DatePicker DateTimePicker TimePicker StepInput SearchField TextArea RadioButton ToggleButton MultiInput Slider RangeSlider CheckBox `.

    CLASS-METHODS view_open_node
      IMPORTING
        ii_open       TYPE REF TO if_sxml_open_element
        parent        TYPE i
        in_item       TYPE abap_bool
      RETURNING
        VALUE(result) TYPE ty_s_view_node.

    CLASS-METHODS view_attr
      IMPORTING
        node          TYPE ty_s_view_node
        attr          TYPE clike
      RETURNING
        VALUE(result) TYPE string.

    "! Button#btnSave.press - where a violation is
    CLASS-METHODS view_where
      IMPORTING
        node          TYPE ty_s_view_node
        attr          TYPE clike
      RETURNING
        VALUE(result) TYPE string.

    CLASS-METHODS view_is_handler
      IMPORTING
        name          TYPE clike
        value         TYPE clike
      RETURNING
        VALUE(result) TYPE abap_bool.

    CLASS-METHODS view_check_enum
      IMPORTING
        node          TYPE ty_s_view_node
      RETURNING
        VALUE(result) TYPE string_table.

    CLASS-METHODS view_check_handler
      IMPORTING
        node          TYPE ty_s_view_node
      RETURNING
        VALUE(result) TYPE string_table.

    CLASS-METHODS view_check_backend
      IMPORTING
        part          TYPE string
        where         TYPE string
      RETURNING
        VALUE(result) TYPE string_table.

    CLASS-METHODS view_check_frontend
      IMPORTING
        part          TYPE string
        where         TYPE string
      RETURNING
        VALUE(result) TYPE string_table.

    CLASS-METHODS view_check_item
      IMPORTING
        node          TYPE ty_s_view_node
      RETURNING
        VALUE(result) TYPE string_table.

    "! the quoted value an expression binding ends with - {= ${/S} || 'None' }
    "! answers None, an expression without one answers nothing
    CLASS-METHODS view_last_literal
      IMPORTING
        val           TYPE clike
      RETURNING
        VALUE(result) TYPE string.

    CLASS-METHODS view_arg_simple
      IMPORTING
        val           TYPE clike
      RETURNING
        VALUE(result) TYPE abap_bool.

    "! val split at sep where sep stands outside quotes and brackets, each
    "! part condensed
    CLASS-METHODS view_split
      IMPORTING
        val           TYPE clike
        sep           TYPE clike
      RETURNING
        VALUE(result) TYPE string_table.
    "! the view XML as UTF-8 for the sXML reader - CL_ABAP_CONV_CODEPAGE where
    "! it exists (ABAP Cloud, 7.55 on), CL_ABAP_CONV_OUT_CE before; called
    "! dynamically so the class activates on both
    CLASS-METHODS conv_xstring
      IMPORTING
        val           TYPE string
      RETURNING
        VALUE(result) TYPE xstring
      RAISING
        cx_dynamic_check.

  PRIVATE SECTION.
ENDCLASS.


CLASS /z2ui5/cl_frontend_view IMPLEMENTATION.

  METHOD check_xml.

    DATA lt_node TYPE ty_t_view_node.
    DATA lt_found TYPE string_table.

    IF xml IS INITIAL.
      RETURN.
    ENDIF.
    TRY.
        lt_node = parse_xml( xml ).
      CATCH /z2ui5/cx_ui5_util_error INTO DATA(x).
        INSERT |V1 the XML is not well-formed: { x->get_text( ) }| INTO TABLE result.
        RETURN.
    ENDTRY.

    LOOP AT lt_node INTO DATA(ls_node).
      lt_found = view_check_enum( ls_node ).
      INSERT LINES OF lt_found INTO TABLE result.
      lt_found = view_check_handler( ls_node ).
      INSERT LINES OF lt_found INTO TABLE result.
      IF check_items = abap_true AND ls_node-in_item = abap_true.
        lt_found = view_check_item( ls_node ).
        INSERT LINES OF lt_found INTO TABLE result.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD parse_xml.

    " sXML, not iXML: the reader the framework already parses its JSON with
    " (z2ui5_cl_ui5_ajs) - released on ABAP Cloud and there on 7.02. The
    " stack of the open elements names every element's parent
    DATA lt_open TYPE STANDARD TABLE OF i WITH EMPTY KEY.
    DATA lv_parent TYPE i.
    DATA lv_index TYPE i.
    DATA lv_in_item TYPE abap_bool.
    FIELD-SYMBOLS <ls_parent> TYPE ty_s_view_node.

    TRY.
        DATA(li_reader) = cl_sxml_string_reader=>create( conv_xstring( CONV string( xml ) ) ).
        DO.
          DATA(li_node) = li_reader->read_next_node( ).
          IF li_node IS NOT BOUND.
            EXIT.
          ENDIF.
          IF li_node->type = if_sxml_node=>co_nt_element_close.
            DELETE lt_open INDEX lines( lt_open ).
            CONTINUE.
          ELSEIF li_node->type <> if_sxml_node=>co_nt_element_open.
            CONTINUE.
          ENDIF.
          CLEAR: lv_parent, lv_in_item.
          IF lt_open IS NOT INITIAL.
            lv_parent = lt_open[ lines( lt_open ) ].
            ASSIGN result[ lv_parent ] TO <ls_parent>.
            " the children of a template aggregation are cloned per row
            lv_in_item = xsdbool( <ls_parent>-in_item = abap_true
                                  OR <ls_parent>-name = `template`
                                  OR <ls_parent>-name = `rowSettingsTemplate` ).
          ENDIF.
          DATA(ls_node) = view_open_node( ii_open = CAST #( li_node )
                                          parent  = lv_parent
                                          in_item = lv_in_item ).
          INSERT ls_node INTO TABLE result.
          lv_index = lines( result ).
          INSERT lv_index INTO TABLE lt_open.
        ENDDO.
      CATCH cx_root INTO DATA(x).
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
          EXPORTING val = x.
    ENDTRY.

  ENDMETHOD.

  METHOD view_open_node.

    result-name    = ii_open->qname-name.
    result-prefix  = ii_open->prefix.
    result-parent  = parent.
    " a ColumnListItem is the row template of a sap.m.Table or List
    result-in_item = xsdbool( in_item = abap_true OR result-name = `ColumnListItem` ).

    DATA(lt_attr) = ii_open->get_attributes( ).
    LOOP AT lt_attr INTO DATA(li_attr).
      IF li_attr->qname-name = `xmlns` OR li_attr->prefix = `xmlns`.
        CONTINUE.
      ENDIF.
      DATA(ls_attr) = VALUE ty_s_view_attr( name  = li_attr->qname-name
                                            value = li_attr->get_value( ) ).
      INSERT ls_attr INTO TABLE result-t_attr.
      IF ls_attr-name = `id` AND li_attr->prefix IS INITIAL.
        result-id = ls_attr-value.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD view_attr.

    LOOP AT node-t_attr INTO DATA(ls_attr) WHERE name = attr. "#EC CI_SORTSEQ
      result = ls_attr-value.
      RETURN.
    ENDLOOP.

  ENDMETHOD.

  METHOD view_where.

    result = node-name.
    IF node-id IS NOT INITIAL.
      result = |{ result }#{ node-id }|.
    ENDIF.
    result = |{ result }.{ attr }|.

  ENDMETHOD.

  METHOD view_is_handler.

    DATA(lv_value) = condense( CONV string( value ) ).
    result = xsdbool( find( val = c_view_handler
                            sub = | { name } | ) >= 0
                      OR lv_value CP `.eB(*`
                      OR lv_value CP `.eBP(*`
                      OR lv_value CP `.eF(*` ).

  ENDMETHOD.

  METHOD view_check_enum.

    LOOP AT node-t_attr INTO DATA(ls_attr).
      " state of a sap.m.Switch is a boolean, not the enum ValueState
      IF find( val = c_view_enum
               sub = | { ls_attr-name } | ) < 0
          OR ( node-name = `Switch` AND ls_attr-name = `state` ).
        CONTINUE.
      ENDIF.
      DATA(lv_where) = view_where( node = node
                                   attr = ls_attr-name ).
      IF ls_attr-value IS INITIAL.
        INSERT |V2 { lv_where } is empty| INTO TABLE result.
      ELSEIF ls_attr-value(1) <> `{`.
        CONTINUE.
      ELSEIF strlen( ls_attr-value ) < 2 OR ls_attr-value+1(1) <> `=`.
        INSERT |V2 { lv_where } = "{ ls_attr-value }": a plain binding renders an initial value as an empty string|
               INTO TABLE result.
      ELSEIF view_last_literal( ls_attr-value ) IS INITIAL.
        INSERT |V2 { lv_where } = "{ ls_attr-value }": the expression does not end with a quoted fallback value|
               INTO TABLE result.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD view_check_handler.

    DATA lt_found TYPE string_table.

    LOOP AT node-t_attr INTO DATA(ls_attr).
      DATA(lv_where) = view_where( node = node
                                   attr = ls_attr-name ).
      IF node-name = `HTML` AND ls_attr-name = `content` AND ls_attr-value CS `<script`.
        INSERT |V10 { lv_where } contains a script element| INTO TABLE result.
      ENDIF.
      IF ls_attr-value IS INITIAL OR view_is_handler( name  = ls_attr-name
                                                      value = ls_attr-value ) = abap_false.
        CONTINUE.
      ENDIF.
      DATA(lt_part) = view_split( val = ls_attr-value
                                  sep = `;` ).
      LOOP AT lt_part INTO DATA(lv_part) WHERE table_line IS NOT INITIAL. "#EC CI_SORTSEQ
        IF lv_part CP `.eB(*` OR lv_part CP `.eBP(*`.
          lt_found = view_check_backend( part  = lv_part
                                         where = lv_where ).
        ELSEIF lv_part CP `.eF(*`.
          lt_found = view_check_frontend( part  = lv_part
                                          where = lv_where ).
        ELSE.
          lt_found = VALUE #( ( |V10 { lv_where }: "{ lv_part }" is no framework wire (raw JavaScript)| ) ).
        ENDIF.
        INSERT LINES OF lt_found INTO TABLE result.
      ENDLOOP.
    ENDLOOP.

  ENDMETHOD.

  METHOD view_check_backend.

    " .eB(['EVENT'], arg, ...) and .eBP($event, condition, ['EVENT'], arg,
    " ...): the event array, then the arguments up to the last bracket
    DATA lv_name TYPE string.
    DATA(lv_open) = find( val = part
                          sub = `[` ).
    DATA(lv_close) = -1.
    IF lv_open >= 0.
      lv_close = find( val = part
                       sub = `]`
                       off = lv_open ).
    ENDIF.
    DATA(lv_end) = find( val = part
                         sub = `)`
                         occ = -1 ).
    IF lv_close < 0 OR lv_end < lv_close.
      INSERT |V3 { where }: no event array in "{ part }"| INTO TABLE result.
      RETURN.
    ENDIF.

    DATA(lt_name) = view_split( val = substring( val = part
                                                 off = lv_open + 1
                                                 len = lv_close - lv_open - 1 )
                                sep = `,` ).
    IF lt_name IS NOT INITIAL.
      lv_name = lt_name[ 1 ].
    ENDIF.
    IF strlen( lv_name ) < 3 OR lv_name(1) <> `'`.
      INSERT |V3 { where }: the event has no name in "{ part }"| INTO TABLE result.
    ENDIF.

    DATA(lt_arg) = view_split( val = substring( val = part
                                                off = lv_close + 1
                                                len = lv_end - lv_close - 1 )
                               sep = `,` ).
    LOOP AT lt_arg INTO DATA(lv_arg) WHERE table_line IS NOT INITIAL. "#EC CI_SORTSEQ
      IF view_arg_simple( lv_arg ) = abap_false.
        INSERT |V3 { where }: the argument "{ lv_arg }" is not simple| INTO TABLE result.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD view_check_frontend.

    " .eF('ACTION', ...) - the action is a name the framework knows
    " (z2ui5_if_client=>cs_event), never code
    DATA lv_name TYPE string.
    DATA(lv_first) = find( val = part
                           sub = `'` ).
    DATA(lv_second) = -1.
    IF lv_first >= 0.
      lv_second = find( val = part
                        sub = `'`
                        off = lv_first + 1 ).
    ENDIF.
    IF lv_first + 1 < lv_second.
      lv_name = substring( val = part
                           off = lv_first + 1
                           len = lv_second - lv_first - 1 ).
    ENDIF.
    IF lv_name IS INITIAL OR lv_name CN `ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_`.
      INSERT |V10 { where }: "{ part }" names no framework action| INTO TABLE result.
    ENDIF.

  ENDMETHOD.

  METHOD view_check_item.

    " a control in a row template exists once per row: an input there is
    " a table the user edits, which the rule asks to keep out of the rows
    IF find( val = c_view_input
             sub = | { node-name } | ) >= 0
        AND NOT ( node-name = `CheckBox` AND view_attr( node = node
                                                       attr  = `displayOnly` ) = `true` )
        AND NOT ( node-name = `Link` AND view_attr( node = node
                                                   attr  = `href` ) IS NOT INITIAL ).
      INSERT |V11 { node-name }: an interactive control in a row template| INTO TABLE result.
    ENDIF.

    LOOP AT node-t_attr INTO DATA(ls_attr) WHERE value IS NOT INITIAL. "#EC CI_SORTSEQ
      IF view_is_handler( name  = ls_attr-name
                          value = ls_attr-value ) = abap_true.
        INSERT |V11 { view_where( node = node
                                  attr = ls_attr-name ) }: an event handler in a row template| INTO TABLE result.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD view_last_literal.

    " the closing brackets of a chain are skipped: {= a ? 'X' : (b ? 'Y' : 'Z') }
    DATA(lv_text) = shift_right( val = CONV string( val )
                                 sub = ` ` ).
    DATA(lv_len) = strlen( lv_text ).
    IF lv_len < 5 OR substring( val = lv_text
                                off = lv_len - 1
                                len = 1 ) <> `}`.
      RETURN.
    ENDIF.
    lv_text = shift_right( val = substring( val = lv_text
                                            len = lv_len - 1 )
                           sub = ` ` ).
    lv_len = strlen( lv_text ).
    WHILE lv_len > 0 AND substring( val = lv_text
                                    off = lv_len - 1
                                    len = 1 ) = `)`.
      lv_text = shift_right( val = substring( val = lv_text
                                              len = lv_len - 1 )
                             sub = ` ` ).
      lv_len = strlen( lv_text ).
    ENDWHILE.
    IF lv_len < 3 OR substring( val = lv_text
                                off = lv_len - 1
                                len = 1 ) <> `'`.
      RETURN.
    ENDIF.
    DATA(lv_start) = find( val = lv_text
                           sub = `'`
                           occ = -2 ).
    IF lv_start < 0 OR lv_len - 2 <= lv_start.
      RETURN.
    ENDIF.
    result = substring( val = lv_text
                        off = lv_start + 1
                        len = lv_len - lv_start - 2 ).

  ENDMETHOD.

  METHOD view_arg_simple.

    " a literal, ${PATH}, or a $event / $source / $parameters path down to
    " the value - what the frontend resolves through a binding, not code
    CONSTANTS lc_ctx_path TYPE string VALUE `.getBindingContext().getPath()`.
    DATA(lv_arg) = condense( CONV string( val ) ).
    DATA(lv_len) = strlen( lv_arg ).
    IF lv_len = 0 OR lv_arg CO `0123456789` OR lv_arg = `true` OR lv_arg = `false`.
      result = abap_true.
      RETURN.
    ENDIF.
    IF lv_arg(1) = `'`.
      result = xsdbool( lv_len >= 2 AND substring( val = lv_arg
                                                   off = lv_len - 1
                                                   len = 1 ) = `'` ).
      RETURN.
    ENDIF.
    " the path of the row a drop or a selection names:
    " ${$parameters>/draggedControl}.getBindingContext().getPath()
    IF strlen( lc_ctx_path ) < lv_len AND lv_arg CP |*{ lc_ctx_path }|.
      DATA(lv_head) = substring( val = lv_arg
                                 len = lv_len - strlen( lc_ctx_path ) ).
      result = xsdbool( lv_head CP `${$parameters>/*}` AND view_arg_simple( lv_head ) = abap_true ).
      RETURN.
    ENDIF.
    IF lv_len < 4 OR lv_arg(2) <> `${` OR substring( val  = lv_arg
                                                      off = lv_len - 1
                                                      len = 1 ) <> `}`.
      RETURN.
    ENDIF.
    DATA(lv_inner) = substring( val = lv_arg
                                off = 2
                                len = lv_len - 3 ).
    IF lv_inner IS INITIAL OR lv_inner CA ` ?:=()+!&|<'"{}`.
      RETURN.
    ENDIF.
    IF lv_inner(1) = `$` AND ( find( val = lv_inner
                                     sub = `>/` ) < 0
                            OR ( ( lv_inner CS `rowContext` OR lv_inner CS `rowBindingContext` )
                                 AND lv_inner NP `*/sPath` ) ).
      RETURN.
    ENDIF.
    result = abap_true.

  ENDMETHOD.

  METHOD view_split.

    DATA lv_quote TYPE string.
    DATA lv_depth TYPE i.
    DATA lv_from TYPE i.
    DATA lv_part TYPE string.
    DATA(lv_text) = CONV string( val ).
    DATA(lv_len) = strlen( lv_text ).
    DATA(lv_pos) = 0.

    WHILE lv_pos < lv_len.
      DATA(lv_char) = substring( val = lv_text
                                 off = lv_pos
                                 len = 1 ).
      IF lv_quote IS NOT INITIAL.
        CASE lv_char.
          WHEN `\`.
            lv_pos = lv_pos + 1.
          WHEN lv_quote.
            CLEAR lv_quote.
        ENDCASE.
      ELSEIF lv_char = `'` OR lv_char = `"`.
        lv_quote = lv_char.
      ELSEIF lv_char = `(` OR lv_char = `[` OR lv_char = `{`.
        lv_depth = lv_depth + 1.
      ELSEIF lv_char = `)` OR lv_char = `]` OR lv_char = `}`.
        lv_depth = lv_depth - 1.
      ELSEIF lv_char = sep AND lv_depth = 0.
        lv_part = condense( substring( val = lv_text
                                       off = lv_from
                                       len = lv_pos - lv_from ) ).
        INSERT lv_part INTO TABLE result.
        lv_from = lv_pos + 1.
      ENDIF.
      lv_pos = lv_pos + 1.
    ENDWHILE.
    IF lv_from > lv_len.
      lv_from = lv_len.
    ENDIF.
    lv_part = condense( substring( val = lv_text
                                   off = lv_from ) ).
    INSERT lv_part INTO TABLE result.

  ENDMETHOD.

  METHOD check_actions.

    DATA(lv_timers) = 0.
    LOOP AT t_action TRANSPORTING NO FIELDS WHERE table_line = /z2ui5/if_client=>cs_event-start_timer. "#EC CI_SORTSEQ
      lv_timers = lv_timers + 1.
    ENDLOOP.
    IF lv_timers > 1.
      INSERT |V4 { lv_timers } START_TIMER in the follow-up actions of one roundtrip| INTO TABLE result.
    ENDIF.

  ENDMETHOD.

  METHOD conv_xstring.

    DATA lo_conv  TYPE REF TO object.
    DATA lv_class TYPE string.

    TRY.
        lv_class = `CL_ABAP_CONV_CODEPAGE`.
        CALL METHOD (lv_class)=>create_out
          RECEIVING
            instance = lo_conv.
        CALL METHOD lo_conv->(`IF_ABAP_CONV_OUT~CONVERT`)
          EXPORTING
            source = val
          RECEIVING
            result = result.
        RETURN.
      CATCH cx_sy_dyn_call_error ##NO_HANDLER.
        " no CL_ABAP_CONV_CODEPAGE on this release - the classic class below
    ENDTRY.

    lv_class = `CL_ABAP_CONV_OUT_CE`.
    CALL METHOD (lv_class)=>create
      EXPORTING
        encoding = `UTF-8`
      RECEIVING
        conv     = lo_conv.
    CALL METHOD lo_conv->(`CONVERT`)
      EXPORTING
        data   = val
      IMPORTING
        buffer = result.

  ENDMETHOD.

ENDCLASS.
