"! Headless browser simulator for abap2UI5 apps.
"!
"! Drives an app through the same request/response JSON protocol the UI5
"! frontend uses (see abap2UI5 bundle/webapp/core/Server.js), but entirely on the
"! server - no browser required. Each call to start( )/click( ) is one
"! roundtrip: the request struct is filled, z2ui5_cl_ui5_headless runs the
"! app, and the response is replayed the way the frontend replays it - view
"! layers built and torn down, models pushed, messages shown, follow-up
"! actions and the browser-history intent recorded.
"!
"! Typical use in an ABAP Unit test:
"!   DATA(sim) = z2ui5_cl_frontend_sim=&gt;start( `Z2UI5_CL_FRONTEND_EXAMPLE` ).
"!   sim-&gt;set_value( name = `MV_NAME` value = `World` ).
"!   sim-&gt;click( `GREET` ).
"!   cl_abap_unit_assert=&gt;assert_equals( exp = `Hello World!`
"!                                       act = sim-&gt;get_message( ) ).
"!
"! set_value / click / get_value address the app by the names the app author
"! already coded: the bound attribute name ( client-&gt;_bind( mv_name ) - model
"! path /MV_NAME ) and the event id ( client-&gt;_event( `GREET` ) ). Values a
"! browser sends as something other than text go through set_json( ) and its
"! shorthands set_bool( ), set_row( ) and select_row( ); all of them queue an
"! edit into the model of the layer it is made in, and click( ) sends the
"! delta the frontend would build from it.
"!
"! The view layers are the five slots of the frontend: MAIN, the nested
"! views NEST and NEST2 (inserted into MAIN, sharing its model), and the
"! standalone POPUP and POPOVER (each with a model of its own). get_view( )
"! answers the topmost open one, get_layers( ) all of them.
"!
"! Each instance is one browser tab. resume( ) continues a draft-based
"! session from its draft id in a new instance - a new HTTP request, a new
"! work process - which is what a stateless driver (an MCP endpoint, a
"! batch replay) needs. Sticky apps keep no draft and cannot be resumed.
"!
"! App-to-app navigation and timers are followed as the browser follows
"! them: start_called( ) starts an app as the target of a nav_app_call( ),
"! get_nav_called( ) / get_nav_left( ) answer where the last roundtrip went,
"! get_timer( ) the timer the browser holds and tick( ) fires it.
"! get_app_instance( ) is the app instance that answered - the counterparts
"! of z2ui5_cl_ui5_test, the core's deprecated harness, which the README
"! maps method by method.
CLASS /z2ui5/cl_frontend_sim DEFINITION PUBLIC FINAL CREATE PRIVATE.

  PUBLIC SECTION.

    "! The wire protocol this simulator reads (S_FRONT.PROTOCOL of the
    "! response, z2ui5_if_ui5_types=&gt;c_protocol in the core). A response
    "! that names another one is refused, as the frontend refuses it.
    CONSTANTS c_protocol TYPE i VALUE 3.

    TYPES:
      "! One message the frontend would have shown - a toast or a message box.
      "! roundtrip counts the roundtrips of this instance (1 = start( )), so a
      "! test can tell the messages of the last click( ) from older ones.
      "! type is the severity in the vocabulary agents and UIs share - success,
      "! info, warning or error; method is the raw sap.m.MessageBox display
      "! method the backend asked for (show for a toast).
      BEGIN OF ty_s_message,
        roundtrip TYPE i,
        source    TYPE string,
        type      TYPE string,
        method    TYPE string,
        text      TYPE string,
        title     TYPE string,
        details   TYPE string,
      END OF ty_s_message.
    TYPES ty_t_message TYPE STANDARD TABLE OF ty_s_message WITH DEFAULT KEY.

    TYPES:
      "! One open view layer. layer is a z2ui5_if_client=&gt;cs_view value
      "! (MAIN, NEST, NEST2, POPUP, POPOVER). model is the JSON model the layer
      "! is bound against - a nested view answers the MAIN model it inherits.
      "! app is the class that displayed it. anchor_id is the control a popover
      "! opens by, or the control a nested view is inserted into. roundtrip is
      "! the roundtrip that displayed the layer.
      BEGIN OF ty_s_layer,
        layer     TYPE string,
        xml       TYPE string,
        model     TYPE string,
        app       TYPE string,
        anchor_id TYPE string,
        roundtrip TYPE i,
      END OF ty_s_layer.
    TYPES ty_t_layer TYPE STANDARD TABLE OF ty_s_layer WITH DEFAULT KEY.

    TYPES:
      "! One follow-up action of the last response - what the app queued with
      "! follow_up_action( ), message_toast_display( ) and friends, run by the
      "! frontend after rendering. name is the first array element (SET_FOCUS,
      "! MESSAGE_TOAST, CONTROL_GLOBAL, ...), t_arg the further elements as
      "! text (an object or array argument as its JSON), json the raw entry.
      BEGIN OF ty_s_action,
        name  TYPE string,
        t_arg TYPE string_table,
        json  TYPE string,
      END OF ty_s_action.
    TYPES ty_t_action TYPE STANDARD TABLE OF ty_s_action WITH DEFAULT KEY.

    TYPES:
      "! The browser-history intent - read-only, nothing is navigated. All
      "! fields but routing describe the LAST response only: the options of its
      "! S_FRONT.NAV section (empty when it carried no nav intent) and whether
      "! its MAIN display played as a way back. routing is the hash-routing
      "! mode the frontend currently holds (KEEP / FRESH / DEFAULT, empty for
      "! none), kept across roundtrips the way the frontend keeps it.
      BEGIN OF ty_s_nav,
        routing               TYPE string,
        set_nav_routing       TYPE string,
        set_app_state_active  TYPE abap_bool,
        set_push_state        TYPE string,
        hash_replace          TYPE string,
        set_hash_event        TYPE string,
        check_nav_app_call    TYPE abap_bool,
        nav_app_call_prev_app TYPE string,
        nav_app_call_prev_id  TYPE string,
        nav_back              TYPE abap_bool,
        transition            TYPE string,
      END OF ty_s_nav.

    TYPES:
      "! The timer the browser holds for the app - armed by a START_TIMER
      "! follow-up action (what client-&gt;timer_set( ) and
      "! cs_event-start_timer send), ended by STOP_TIMER (timer_stop( ),
      "! cs_event-stop_timer). One timer per tab, as in the frontend: a new
      "! START_TIMER replaces it. A one-shot timer (repeat initial) is spent
      "! by every roundtrip that does not arm it again, a repeating one keeps
      "! running until a STOP_TIMER or a navigation to another app. Empty when
      "! no timer runs.
      BEGIN OF ty_s_timer,
        event    TYPE string,
        delay_ms TYPE i,
        no_busy  TYPE abap_bool,
        repeat   TYPE abap_bool,
      END OF ty_s_timer.

    "! Start an app - one roundtrip without an id, mirroring the browser's
    "! first POST with ?app_start=&lt;class name&gt;.
    "! @parameter app    | Global class name of the app to start (e.g. `Z2UI5_CL_FRONTEND_EXAMPLE`).
    "! @parameter result | The simulator instance, holding the first response.
    CLASS-METHODS start
      IMPORTING
        app           TYPE clike
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Start an app instance the test prepared - a local test class, or an
    "! app given a constructor parameter or an attribute before - in place of
    "! a class name: the first roundtrip runs THIS instance (the app
    "! parameter of z2ui5_cl_ui5_headless-&gt;request( )). Every later roundtrip
    "! restores the app from its draft, as in the browser.
    "! @parameter app    | The app instance to start.
    "! @parameter result | The simulator instance, holding the first response.
    CLASS-METHODS start_instance
      IMPORTING
        app           TYPE REF TO /z2ui5/if_app
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Start an app instance as the TARGET of a nav_app_call( ) - how a popup
    "! app, a value help or a confirmation is reached. A caller of the
    "! simulator's own is started with start_instance( ) and calls app in its
    "! first main( ); the first response is the called app's, which runs with
    "! check_on_init( ) and check_on_navigated( ) true and finds a previous
    "! app on the stack (check_app_prev_stack( ), get_app_prev( )). Its
    "! nav_app_leave( ) goes back to that caller, which shows nothing, and
    "! get_nav_left( ) then answers the instance that left, with its result.
    "! get_nav_called( ) is the app after the first roundtrip.
    "! @parameter app    | The app instance to call.
    "! @parameter result | The simulator instance, holding the response of the called app.
    CLASS-METHODS start_called
      IMPORTING
        app           TYPE REF TO /z2ui5/if_app
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Continue a draft-based session in a new instance - typically in a new
    "! request. The draft must exist for the current user; it does not for a
    "! sticky app (stateful sessions keep no draft), an expired id or another
    "! user's id, and the call raises then.
    "!
    "! No roundtrip happens by default: the next click( ) sends the id, the
    "! pending delta and the event, exactly what the browser sends. What the
    "! browser still knows and the backend does not - the view XML of each
    "! layer - comes from state, the string get_state( ) returned at the end
    "! of the previous request. Without state the instance knows the app
    "! class and the model of the draft, but no view and no layer.
    "! @parameter id      | Draft id to continue from (get_id( ) of the previous request).
    "! @parameter state   | Optional: get_state( ) of the previous request - restores the layers.
    "! @parameter refresh | abap_true: re-request the view with a restore roundtrip (the request a
    "!                       browser reload sends for a routed app). The app runs check_on_navigated( )
    "!                       and, written the canonical way, displays its main view again. A popup
    "!                       is only back if the app re-opens it there. Mints a new draft id.
    "! @parameter result  | The simulator instance.
    CLASS-METHODS resume
      IMPORTING
        id            TYPE clike
        state         TYPE clike     OPTIONAL
        refresh       TYPE abap_bool DEFAULT abap_false
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Set a value into the model delta of the NEXT roundtrip - the equivalent
    "! of typing into a bound input. No roundtrip happens yet; the value is sent
    "! on the following click( ) as a JSON string, the way an input hands it
    "! over (see set_json( ) for where it goes and how it is sent).
    "! @parameter name   | Bound attribute / model path (e.g. `MV_NAME` or `/MS_DATA/FIELD`).
    "! @parameter value  | The value to send.
    "! @parameter layer  | Optional: the layer typed into (default: the topmost open one).
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS set_value
      IMPORTING
        name          TYPE clike
        value         TYPE clike
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Set a raw JSON value at a model path into the delta of the NEXT
    "! roundtrip - what a two-way binding writes into the browser's model: a
    "! CheckBox a boolean, a MultiComboBox an array of keys, a StepInput a
    "! number.
    "!
    "! The edit goes into the model of the layer it is made in - the own copy
    "! of an open popup or popover, else the MAIN model the nested views
    "! share - and travels with the next click( ) fired from that layer.
    "! The delta is built the way the frontend builds it
    "! (Lib.buildDeltaFromPaths), from that model with every edit applied: a
    "! table cell (/TAB/row/COL, nested /TAB/row/SUB/row/COL) as a row delta
    "! TAB.__delta.row.COL, every other path - a scalar, a structure field,
    "! an array, a cell of a table inside a structure - as the whole
    "! top-level attribute.
    "! @parameter path   | Model path as the frontend records it, array indices 0-based (e.g. `MV_FLAG`,
    "!                     `/MS_DATA/T_POS/1/QTY`). Names are upper-cased, the leading / is optional.
    "! @parameter json   | The value as JSON: `true`, `42`, `"text"`, `["A","B"]`, `{"F":1}` or `null`.
    "! @parameter layer  | Optional: the layer the edit is made in (default: the topmost open one).
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS set_json
      IMPORTING
        path          TYPE clike
        json          TYPE clike
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Set a boolean into the delta of the NEXT roundtrip - a CheckBox or a
    "! Switch, sent as JSON true / false like the browser sends it.
    "! @parameter name   | Bound attribute / model path (e.g. `MV_ACTIVE`).
    "! @parameter value  | abap_true sends true, anything else false.
    "! @parameter layer  | Optional: the layer the edit is made in (default: the topmost open one).
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS set_bool
      IMPORTING
        name          TYPE clike
        value         TYPE abap_bool DEFAULT abap_true
        layer         TYPE clike     OPTIONAL
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Set one cell of a bound table into the delta of the NEXT roundtrip - the
    "! equivalent of typing into an input of a table row. Sent the way the
    "! frontend sends it, as a row delta (TABLE.__delta.row.COLUMN) - or, for
    "! a table inside a structure, with the whole structure.
    "! @parameter table  | Bound table attribute (e.g. `MT_ITEM`, or `MS_DATA/T_POS`).
    "! @parameter row    | Row index, 1-based as in ABAP.
    "! @parameter column | Column name (e.g. `QTY`).
    "! @parameter value  | The value to send.
    "! @parameter layer  | Optional: the layer the edit is made in (default: the topmost open one).
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS set_cell
      IMPORTING
        table         TYPE clike
        row           TYPE i
        column        TYPE clike
        value         TYPE clike
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Set several cells of one table row into the delta of the NEXT
    "! roundtrip - every member of a JSON object is one cell, typed in column
    "! by column, sent as one row delta.
    "! @parameter table  | Bound table attribute (e.g. `MT_ITEM`).
    "! @parameter row    | Row index, 1-based as in ABAP.
    "! @parameter json   | A JSON object, column name to value (e.g. `{"QTY":3,"NAME":"Pen"}`).
    "! @parameter layer  | Optional: the layer the edit is made in (default: the topmost open one).
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS set_row
      IMPORTING
        table         TYPE clike
        row           TYPE i
        json          TYPE clike
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Select or deselect a table row - what a MultiSelect / SingleSelect
    "! table writes into the column its items bind selected to: a boolean
    "! cell, sent as a row delta.
    "! @parameter table    | Bound table attribute (e.g. `MT_ITEM`).
    "! @parameter row      | Row index, 1-based as in ABAP.
    "! @parameter column   | The column the items bind selected to (e.g. `SELKZ`).
    "! @parameter selected | abap_true selects, abap_false deselects.
    "! @parameter layer    | Optional: the layer the edit is made in (default: the topmost open one).
    "! @parameter result   | The simulator instance (for fluent chaining).
    METHODS select_row
      IMPORTING
        table         TYPE clike
        row           TYPE i
        column        TYPE clike
        selected      TYPE abap_bool DEFAULT abap_true
        layer         TYPE clike     OPTIONAL
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Close a layer in the browser only - what a frontend event does
    "! (follow_up_action( cs_event-popup_close ) wired in the view, the
    "! VIEW_SLOTS destroy action): no roundtrip, the backend is not told. The
    "! layer and the unsent edits of its model are gone; get_layers( ) and
    "! get_state( ) reflect it. A layer that is not open is left as it is, as
    "! on the frontend.
    "! @parameter layer  | A z2ui5_if_client=>cs_view value (POPUP, POPOVER, NEST, NEST2, MAIN).
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS close_layer
      IMPORTING
        layer         TYPE clike
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Fire an event - the equivalent of clicking a button. Sends the pending
    "! edits of the firing layer's model together with the event and parses
    "! the response; edits made in another layer's model stay pending. With
    "! set_check_events( ) on, an event that is not wired in the firing layer
    "! raises instead (see check_event_exists( )), and so does an event of the
    "! MAIN view while a dialog is open.
    "! @parameter event  | Event id as registered via client->_event( ).
    "! @parameter t_arg  | Optional event arguments (client->get_event_arg( )).
    "! @parameter layer  | Optional: the layer whose view fires it (default: the topmost open one).
    "! @parameter timer  | abap_true: the event is the tick of a START_TIMER follow-up action, not a
    "!                     click - sent with S_FRONT.TIMER, as the frontend marks a tick. A tick that
    "!                     leaves the app unchanged is answered with the draft id it continued.
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS click
      IMPORTING
        event         TYPE clike
        t_arg         TYPE string_table OPTIONAL
        layer         TYPE clike        OPTIONAL
        timer         TYPE abap_bool    DEFAULT abap_false
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Press a control wired with client-&gt;_event_nav_app_leave( ) - a Page's
    "! navButtonPress, a Cancel button: the click( ) of that wire. The app
    "! leaves to the previous app on the stack, as nav_app_leave( ) in a
    "! handler does; with set_check_events( ) on, the wire has to be in the
    "! firing layer.
    "! @parameter layer  | Optional: the layer whose view fires it (default: the topmost open one).
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS leave
      IMPORTING
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! The tick of the timer the app runs (get_timer( )) - a roundtrip for
    "! its event, sent with S_FRONT.TIMER as the frontend marks a tick, with
    "! the pending edits of the MAIN model (the frontend fires a tick from its
    "! MAIN view). Not checked against the view: a timer event is wired in
    "! none. Raises when no timer runs - a one-shot timer is spent by every
    "! roundtrip that does not arm it again, and STOP_TIMER or a navigation
    "! to another app ends any timer. click( event timer = abap_true ) sends
    "! a tick of any event.
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS tick
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Opt-in validation of click( ): with abap_true, an event that is not
    "! wired in the active layer raises z2ui5_cx_ui5_util_error naming the
    "! events that are - a test (or an agent) cannot drive a flow no user
    "! could perform. Off by default, so tests that exercise the protocol
    "! directly keep working.
    "! @parameter val    | abap_true switches the check on.
    "! @parameter result | The simulator instance (for fluent chaining).
    METHODS set_check_events
      IMPORTING
        val           TYPE abap_bool DEFAULT abap_true
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/cl_frontend_sim.

    "! Whether the event is wired (client->_event( )) in the active layer -
    "! the topmost one: an open popover, else an open popup, else the MAIN view
    "! together with its nested views. A heuristic on the view XML, not a
    "! control tree: visibility and enablement are not evaluated, and events
    "! fired by timers or keyboard shortcuts are not wired in a view.
    "! @parameter event | Event id.
    "! @parameter layer | Optional: a z2ui5_if_client=>cs_view value instead of the active layer.
    METHODS check_event_exists
      IMPORTING
        event         TYPE clike
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE abap_bool.

    "! The events wired in the active layer (see check_event_exists( )), or
    "! in the given one, in view order, each once. MAIN, NEST and NEST2 answer
    "! the main view together with its nested views.
    "! @parameter layer | Optional: a z2ui5_if_client=>cs_view value.
    METHODS get_events
      IMPORTING
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE string_table.

    "! The control ids (id="...") of the active layer (see
    "! check_event_exists( )), or of the given one, in view order, each once.
    "! MAIN, NEST and NEST2 answer the main view together with its nested
    "! views. Only the ids the app wrote into its view - a view without ids
    "! answers an empty table.
    "! @parameter layer | Optional: a z2ui5_if_client=>cs_view value.
    METHODS get_ids
      IMPORTING
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE string_table.

    "! Whether a control with this id is in the active (or given) layer - the
    "! assertion a recorded journey makes on the screen it reached.
    "! @parameter id    | Control id as the app wrote it into the view.
    "! @parameter layer | Optional: a z2ui5_if_client=>cs_view value instead of the active layer.
    METHODS check_id_exists
      IMPORTING
        id            TYPE clike
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE abap_bool.

    "! View XML of the topmost open layer (popover, else popup, else the MAIN
    "! view), or of the given layer. Empty when the layer is not open.
    "! @parameter layer | Optional: a z2ui5_if_client=>cs_view value (MAIN, NEST, NEST2, POPUP, POPOVER).
    METHODS get_view
      IMPORTING
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE string.

    "! View XML of the open popup - empty when none is open.
    METHODS get_popup
      RETURNING
        VALUE(result) TYPE string.

    "! View XML of the open popover - empty when none is open.
    METHODS get_popover
      RETURNING
        VALUE(result) TYPE string.

    "! Name of the topmost open layer (POPOVER, POPUP or MAIN); empty when
    "! nothing is displayed.
    METHODS get_layer
      RETURNING
        VALUE(result) TYPE string.

    "! Every open layer with view XML and model, in slot order (MAIN, NEST,
    "! NEST2, POPUP, POPOVER).
    METHODS get_layers
      RETURNING
        VALUE(result) TYPE ty_t_layer.

    "! The JSON model of the topmost open layer, or of the given one - the
    "! last model the response carried when no layer is open.
    "! @parameter layer | Optional: a z2ui5_if_client=>cs_view value.
    METHODS get_model
      IMPORTING
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE string.

    "! Read a value from the model of the topmost open layer (or the given
    "! one), falling back to the last model the server sent. Reflects the
    "! model the layer holds - what the server sent, plus the values that
    "! went out with a roundtrip - not an echo of a pending set_value( ).
    "! @parameter name  | Bound attribute / model path (e.g. `MV_NAME`). A table row counts from 1, as
    "!                     in set_cell( ) - `MT_ITEM/2/QTY` is the second row - unlike the 0-based path
    "!                     set_json( ) takes.
    "! @parameter layer | Optional: a z2ui5_if_client=>cs_view value.
    METHODS get_value
      IMPORTING
        name          TYPE clike
        layer         TYPE clike OPTIONAL
      RETURNING
        VALUE(result) TYPE string.

    "! Text of the last message toast or message box of the last response
    "! (empty if the last roundtrip produced none) - the convenience
    "! accessor over get_messages( ).
    METHODS get_message
      RETURNING
        VALUE(result) TYPE string.

    "! Every message of this instance, oldest first, with source (toast /
    "! box), severity and roundtrip number.
    "! @parameter only_last | abap_true: only the messages of the last roundtrip.
    METHODS get_messages
      IMPORTING
        only_last     TYPE abap_bool DEFAULT abap_false
      RETURNING
        VALUE(result) TYPE ty_t_message.

    "! The view rules of abap2UI5 on what the browser holds now - every open
    "! layer (z2ui5_cl_frontend_view=&gt;check_xml( ), each line prefixed
    "! with the layer) and the follow-up actions of the last response (V4).
    "! Empty when every rule is kept - assert it after each step:
    "!   cl_abap_unit_assert=&gt;assert_initial( sim-&gt;check_view( ) ).
    "! @parameter check_items | abap_false leaves out V11 (an app whose table
    "!                          rows carry inputs or presses on purpose)
    METHODS check_view
      IMPORTING
        check_items   TYPE abap_bool DEFAULT abap_true
      RETURNING
        VALUE(result) TYPE string_table.

    "! The follow-up actions of the last response, in the order the frontend
    "! runs them.
    METHODS get_actions
      RETURNING
        VALUE(result) TYPE ty_t_action.

    "! The browser-history intent - see ty_s_nav.
    METHODS get_nav
      RETURNING
        VALUE(result) TYPE ty_s_nav.

    "! The app class that answered the last roundtrip (upper case) - after a
    "! nav_app_call( ) the called one.
    METHODS get_app
      RETURNING
        VALUE(result) TYPE string.

    "! The app INSTANCE that answered the last roundtrip - cast it to its
    "! class to read its attributes (z2ui5_cl_ui5_headless-&gt;get_app( )).
    "! Unbound before the first roundtrip of this instance, so also right
    "! after resume( ). A draft-based app is restored from its draft on every
    "! roundtrip: the next roundtrip runs a NEW instance, so read this again
    "! after every step, and change a value through set_value( ) rather than
    "! on an old reference. A sticky app (set_session_stateful) keeps its
    "! instance across roundtrips.
    METHODS get_app_instance
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/if_app.

    "! The app the last roundtrip navigated FORWARD to - the target of a
    "! nav_app_call( ), or of a nav_app_leave( ) to an app the session did
    "! not come from - which is get_app_instance( ) then. Unbound when the
    "! last roundtrip did not navigate forward.
    "!
    "! Read off what the browser sees, not off the framework: a navigation
    "! is a response that takes the standalone layers down (the backend sends
    "! the teardown of POPUP and POPOVER on every hop, protocol 3) and is
    "! answered by another app - another class, or another instance as told
    "! by z2ui5_if_app-&gt;id_app, which the framework gives every target of
    "! nav_app_call( ) / nav_app_leave( ). Forward or back is decided by the
    "! apps this instance has seen calling: an app reached that called before
    "! is a way back (get_nav_left( )). Not told apart: nav_app_call( me ) of
    "! an instance that was a navigation target before (the same app, the
    "! same id), and a call to a new instance of a class that called before
    "! and was never a target itself (read as a way back).
    METHODS get_nav_called
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/if_app.

    "! The app that LEFT in the last roundtrip - its nav_app_leave( ) went
    "! back to get_app_instance( ), which ran with check_on_nav_back( ).
    "! Unbound when the last roundtrip went back to nobody (see
    "! get_nav_called( ) for how a navigation is told).
    "!
    "! After start_called( ) the instance is exactly the one that left, with
    "! the result it left with: the simulator's caller reads it with
    "! get_app_prev( ). A leave back to an app of the session's own answers
    "! the leaving app as it answered its previous roundtrip - the released
    "! API hands out no other instance of it. For a draft-based app that is
    "! the state BEFORE the leaving roundtrip, so what its main( ) changed
    "! right before nav_app_leave( ) is not in it (a sticky app's is); read
    "! the result off the caller instead, which gets it with
    "! get_app_prev( ).
    METHODS get_nav_left
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/if_app.

    "! The timer the browser holds after the last roundtrip - see ty_s_timer.
    "! Its event is what tick( ) sends.
    METHODS get_timer
      RETURNING
        VALUE(result) TYPE ty_s_timer.

    "! Current draft id - the id the frontend would send with the next request.
    METHODS get_id
      RETURNING
        VALUE(result) TYPE string.

    "! Whether the app runs in a held (sticky) session: the handler is kept
    "! in this instance, and no draft backs the current id - such a session
    "! ends with the instance and cannot be resumed.
    METHODS is_sticky
      RETURNING
        VALUE(result) TYPE abap_bool.

    "! What the browser knows and the draft does not, as a JSON string - the
    "! open layers with their view XML and model, the app and the draft id,
    "! the running timer and the apps that called on the way to the current
    "! one. Hand it to resume( ) in the next request. Pending values,
    "! messages, actions and the app instance are not part of it.
    METHODS get_state
      RETURNING
        VALUE(result) TYPE string.

    "! Number of roundtrips this instance performed (start( ) is the first).
    METHODS get_roundtrip
      RETURNING
        VALUE(result) TYPE i.

    "! Raw response JSON of the last roundtrip (for debugging / assertions).
    METHODS get_response_json
      RETURNING
        VALUE(result) TYPE string.

    "! Raw request JSON of the last roundtrip - also of one that failed -
    "! with the model delta as it went out (for debugging / assertions).
    METHODS get_request_json
      RETURNING
        VALUE(result) TYPE string.

  PROTECTED SECTION.

  PRIVATE SECTION.

    TYPES:
      "! Who an app is, for telling a navigation: its class (as S_FRONT.APP
      "! names it) and its z2ui5_if_app-&gt;id_app - set by the framework on
      "! every target of a nav_app_call( ) / nav_app_leave( ), carried in
      "! the draft.
      BEGIN OF ty_s_app_key,
        name TYPE string,
        id   TYPE string,
      END OF ty_s_app_key.
    TYPES ty_t_app_key TYPE STANDARD TABLE OF ty_s_app_key WITH DEFAULT KEY.

    TYPES:
      BEGIN OF ty_s_state,
        version     TYPE i,
        id          TYPE string,
        app         TYPE string,
        routing     TYPE string,
        model_last  TYPE string,
        t_layer     TYPE ty_t_layer,
        timer       TYPE ty_s_timer,
        app_key     TYPE ty_s_app_key,
        t_nav_stack TYPE ty_t_app_key,
      END OF ty_s_state.

    TYPES:
      "! One edit not sent yet: the model it was made in (MAIN, POPUP or
      "! POPOVER), the model path (array indices 0-based) and the value.
      BEGIN OF ty_s_edit,
        model TYPE string,
        path  TYPE string,
        val   TYPE REF TO /z2ui5/if_ui5_ajs,
      END OF ty_s_edit.
    TYPES ty_t_edit TYPE STANDARD TABLE OF ty_s_edit WITH DEFAULT KEY.

    TYPES:
      "! One row step of a table edit path (Lib.js parseDeltaSteps): the row,
      "! the field, and whether the field is the edited leaf or a nested table.
      BEGIN OF ty_s_step,
        row   TYPE string,
        field TYPE string,
        leaf  TYPE abap_bool,
      END OF ty_s_step.
    TYPES ty_t_step TYPE STANDARD TABLE OF ty_s_step WITH DEFAULT KEY.

    " the browser tab: one roundtrip each, a stateful app kept between them
    DATA mo_tab          TYPE REF TO /z2ui5/cl_ui5_headless.
    DATA mt_edit         TYPE ty_t_edit.
    DATA mv_id           TYPE string.
    DATA mv_app          TYPE string.
    DATA mv_model_last   TYPE string.
    DATA mt_layer        TYPE ty_t_layer.
    DATA mt_message      TYPE ty_t_message.
    DATA mt_action       TYPE ty_t_action.
    DATA ms_nav          TYPE ty_s_nav.
    DATA mv_roundtrip    TYPE i.
    DATA mv_check_events TYPE abap_bool.
    DATA mv_resp_json    TYPE string.
    DATA mv_req_json     TYPE string.
    DATA ms_timer        TYPE ty_s_timer.
    " the app instance that answered the last roundtrip, and who it is
    DATA mo_app_last     TYPE REF TO /z2ui5/if_app.
    DATA ms_app_key      TYPE ty_s_app_key.
    " the apps that called on the way to the current one, oldest first
    DATA mt_nav_stack    TYPE ty_t_app_key.
    DATA mo_nav_called   TYPE REF TO /z2ui5/if_app.
    DATA mo_nav_left     TYPE REF TO /z2ui5/if_app.
    " the last response took both standalone layers down or replaced them -
    " what every navigation hop sends (and every app start)
    DATA mv_views_hop    TYPE abap_bool.

    "! One roundtrip. route_app / route_draft are S_FRONT.ROUTE of an app
    "! start - what the frontend's router parsed out of the hash; timer marks
    "! the tick of a START_TIMER (S_FRONT.TIMER).
    METHODS roundtrip
      IMPORTING
        event       TYPE clike        OPTIONAL
        search      TYPE clike        OPTIONAL
        hash        TYPE clike        OPTIONAL
        route_app   TYPE clike        OPTIONAL
        route_draft TYPE clike        OPTIONAL
        timer       TYPE abap_bool    DEFAULT abap_false
        t_arg       TYPE string_table OPTIONAL
        model       TYPE string       DEFAULT /z2ui5/if_client=>cs_view-main
        app         TYPE REF TO /z2ui5/if_app OPTIONAL.

    METHODS build_request
      IMPORTING
        event         TYPE clike        OPTIONAL
        search        TYPE clike        OPTIONAL
        hash          TYPE clike        OPTIONAL
        route_app     TYPE clike        OPTIONAL
        route_draft   TYPE clike        OPTIONAL
        timer         TYPE abap_bool    DEFAULT abap_false
        t_arg         TYPE string_table OPTIONAL
        delta         TYPE REF TO /z2ui5/if_ui5_ajs OPTIONAL
      RETURNING
        VALUE(result) TYPE string.

    METHODS layer_check
      IMPORTING
        layer         TYPE clike
      RETURNING
        VALUE(result) TYPE string.

    METHODS model_key
      IMPORTING
        layer         TYPE clike
      RETURNING
        VALUE(result) TYPE string.

    METHODS edit_add
      IMPORTING
        path  TYPE clike
        val   TYPE REF TO /z2ui5/if_ui5_ajs
        layer TYPE clike.

    METHODS edits_prune.

    METHODS delta_build
      IMPORTING
        model TYPE string
      EXPORTING
        delta TYPE REF TO /z2ui5/if_ui5_ajs
        data  TYPE string.

    METHODS delta_copy
      IMPORTING
        from      TYPE REF TO /z2ui5/if_ui5_ajs
        from_path TYPE string
        to        TYPE REF TO /z2ui5/if_ui5_ajs
        to_path   TYPE string
      RAISING
        /z2ui5/cx_ui5_ajs_error.

    CLASS-METHODS delta_steps
      IMPORTING
        t_seg         TYPE string_table
      RETURNING
        VALUE(result) TYPE ty_t_step.

    CLASS-METHODS json_path
      IMPORTING
        json          TYPE REF TO /z2ui5/if_ui5_ajs
        path          TYPE string
      RETURNING
        VALUE(result) TYPE string.

    CLASS-METHODS json_parse_value
      IMPORTING
        json          TYPE clike
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/if_ui5_ajs.

    CLASS-METHODS json_of_string
      IMPORTING
        value         TYPE clike
      RETURNING
        VALUE(result) TYPE REF TO /z2ui5/if_ui5_ajs.

    CLASS-METHODS row_path
      IMPORTING
        table         TYPE clike
        row           TYPE i
        column        TYPE clike
      RETURNING
        VALUE(result) TYPE string.

    METHODS parse_response
      IMPORTING
        json TYPE string.

    METHODS parse_view
      IMPORTING
        resp  TYPE REF TO /z2ui5/if_ui5_ajs
        slot  TYPE string
        model TYPE string.

    METHODS parse_custom_action
      IMPORTING
        resp TYPE REF TO /z2ui5/if_ui5_ajs
        path TYPE string.

    METHODS parse_nav
      IMPORTING
        resp TYPE REF TO /z2ui5/if_ui5_ajs
        path TYPE string.

    METHODS json_args
      IMPORTING
        resp          TYPE REF TO /z2ui5/if_ui5_ajs
        path          TYPE string
      RETURNING
        VALUE(result) TYPE string_table.

    METHODS message_add
      IMPORTING
        source TYPE string
        method TYPE string
        text   TYPE string
        opt    TYPE REF TO /z2ui5/if_ui5_ajs OPTIONAL.

    METHODS layer_display
      IMPORTING
        layer     TYPE string
        xml       TYPE string
        model     TYPE string
        anchor_id TYPE string.

    METHODS layer_destroy
      IMPORTING
        layer TYPE string.

    METHODS layer_top
      RETURNING
        VALUE(result) TYPE string.

    METHODS layer_read
      IMPORTING
        layer         TYPE string
      RETURNING
        VALUE(result) TYPE ty_s_layer.

    METHODS model_of_layer
      IMPORTING
        layer         TYPE string
      RETURNING
        VALUE(result) TYPE string.

    METHODS events_of_xml
      IMPORTING
        xml           TYPE string
      CHANGING
        ct_event      TYPE string_table.

    METHODS ids_of_xml
      IMPORTING
        xml           TYPE string
      CHANGING
        ct_id         TYPE string_table.

    METHODS layers_of_active
      IMPORTING
        layer         TYPE clike
      RETURNING
        VALUE(result) TYPE string_table.

    METHODS restore_state
      IMPORTING
        state TYPE clike.

    METHODS restore_draft.

    "! Whether the last roundtrip navigated, and which way - sets
    "! mo_nav_called / mo_nav_left, ends the timer on a hop.
    "! @parameter key_before  | who answered the roundtrip before - initial when unknown (a resume without state)
    "! @parameter app_before  | the class name the roundtrip before answered with
    "! @parameter prev        | the instance that answered the roundtrip before
    METHODS nav_detect
      IMPORTING
        key_before TYPE ty_s_app_key
        app_before TYPE string
        prev       TYPE REF TO /z2ui5/if_app.

    "! The timer after the last response's follow-up actions.
    METHODS timer_read.

    CLASS-METHODS app_key
      IMPORTING
        app           TYPE REF TO /z2ui5/if_app
      RETURNING
        VALUE(result) TYPE ty_s_app_key.

    CLASS-METHODS conv_name_to_path
      IMPORTING
        name          TYPE clike
      RETURNING
        VALUE(result) TYPE string.

ENDCLASS.


CLASS /z2ui5/cl_frontend_sim IMPLEMENTATION.

  METHOD start_instance.

    " a first start without a class in the URL - the framework runs the
    " instance it is handed
    CREATE OBJECT result.
    result->mo_app_last = app.
    result->ms_app_key  = app_key( app ).
    result->roundtrip( app = app ).

  ENDMETHOD.

  METHOD start_called.

    " the simulator's caller (lcl_caller, the local implementations) calls
    " the app in its first main( ) - one roundtrip, answered by the app
    DATA temp59 TYPE REF TO lcl_caller.
    CREATE OBJECT temp59 TYPE lcl_caller EXPORTING APP = app.
    result = start_instance( temp59 ).

  ENDMETHOD.

  METHOD start.
    DATA temp13 TYPE string.

    CREATE OBJECT result.
    CLEAR result->ms_app_key.
    temp13 = app.
    result->ms_app_key-name = to_upper( condense( temp13 ) ).
    result->roundtrip( search = |?app_start={ app }| ).

  ENDMETHOD.

  METHOD resume.

    DATA lv_id TYPE string.
    lv_id = id.
    lv_id = condense( lv_id ).

    " the draft is what the next request is restored from - checked here,
    " so a session that cannot be continued fails on resume( ) with a reason
    " instead of on the next click( ) with a restore error
    IF lv_id IS INITIAL
        OR /z2ui5/cl_ui5_headless=>draft_check( lv_id ) = abap_false.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING
          val = |RESUME_NO_DRAFT - no draft { lv_id } for this user. It expired, belongs to another user, | &&
                |or the app runs sticky (a stateful session keeps no draft and cannot be resumed across requests)|.
    ENDIF.

    CREATE OBJECT result.
    result->mv_id = lv_id.

    IF state IS NOT INITIAL.
      result->restore_state( state ).
    ELSE.
      result->restore_draft( ).
    ENDIF.

    IF refresh = abap_true.
      IF result->mv_app IS INITIAL.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
          EXPORTING val = |RESUME_NO_APP - the app class of draft { lv_id } is unknown, it cannot be refreshed|.
      ENDIF.
      " the request a browser reload sends for a routed app: no id, the
      " route #/app/<class>/<draft> in the hash, and what the frontend's
      " router parsed out of it as S_FRONT.ROUTE - the backend restores the
      " draft from the route (z2ui5_cl_ui5_action=>factory_first_start) and
      " runs main( ) with check_on_navigated( ) set
      CLEAR result->mv_id.
      result->roundtrip( hash        = |#/app/{ result->mv_app }/{ lv_id }|
                         route_app   = result->mv_app
                         route_draft = lv_id ).
    ENDIF.

  ENDMETHOD.

  METHOD restore_state.

    DATA ls_state TYPE ty_s_state.
        DATA temp60 TYPE string.
        DATA temp3 TYPE REF TO /z2ui5/cl_ui5_ajs.
        DATA lx TYPE REF TO cx_root.
    TRY.
        temp60 = state.
        temp3 = /z2ui5/cl_ui5_ajs=>parse( temp60 ).
        temp3->to_abap( IMPORTING ev_container = ls_state ).
      CATCH cx_root INTO lx.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
          EXPORTING
            val      = `RESUME_STATE_INVALID - the state is not what get_state( ) returns`
            previous = lx.
    ENDTRY.

    IF ls_state-id <> mv_id.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING val = |RESUME_STATE_STALE - the state belongs to draft { ls_state-id }, not to { mv_id }|.
    ENDIF.

    mv_app         = ls_state-app.
    mv_model_last  = ls_state-model_last.
    mt_layer       = ls_state-t_layer.
    ms_nav-routing = ls_state-routing.
    ms_timer       = ls_state-timer.
    ms_app_key     = ls_state-app_key.
    mt_nav_stack   = ls_state-t_nav_stack.

  ENDMETHOD.

  METHOD restore_draft.
        DATA ls_draft TYPE /z2ui5/cl_ui5_headless=>ty_s_draft.

    " the app class and the model as the client was left holding it - the
    " draft carries both; the view XML it does not
    TRY.
        ls_draft = /z2ui5/cl_ui5_headless=>draft_read( mv_id ).
        mv_app        = ls_draft-app.
        mv_model_last = ls_draft-model.
      CATCH cx_root ##NO_HANDLER.
        " the next roundtrip restores the draft itself and reports what is
        " wrong with it - this is only the read-ahead for get_value( )
    ENDTRY.

  ENDMETHOD.

  METHOD set_value.

    edit_add( path  = name
              val   = json_of_string( value )
              layer = layer ).
    result = me.

  ENDMETHOD.

  METHOD set_json.

    DATA lv_json TYPE string.

    DATA lo_val TYPE REF TO /z2ui5/if_ui5_ajs.
    lo_val = json_parse_value( json ).
    IF lo_val IS NOT BOUND.
      lv_json = json.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING val = |SET_JSON_INVALID - the value for { path } is no JSON value: { lv_json }|.
    ENDIF.

    edit_add( path  = path
              val   = lo_val
              layer = layer ).
    result = me.

  ENDMETHOD.

  METHOD set_bool.

    DATA temp61 TYPE string.
    IF value = abap_true.
      temp61 = `true`.
    ELSE.
      temp61 = `false`.
    ENDIF.
    result = set_json( path  = name
                       json  = temp61
                       layer = layer ).

  ENDMETHOD.

  METHOD set_cell.

    edit_add( path  = row_path( table  = table
                                row    = row
                                column = column )
              val   = json_of_string( value )
              layer = layer ).
    result = me.

  ENDMETHOD.

  METHOD set_row.

    DATA lv_json TYPE string.
    DATA lo_row TYPE REF TO /z2ui5/if_ui5_ajs.
    DATA lt_column TYPE string_table.
    DATA temp62 TYPE string_table.
    DATA lt_path LIKE temp62.
    DATA lv_column LIKE LINE OF lt_column.
      DATA lv_path TYPE string.
    lv_json = json.

    lo_row = json_parse_value( json ).
    IF lo_row IS NOT BOUND OR lo_row->get_node_type( `/` ) <> /z2ui5/if_ui5_ajs_types=>node_type-object.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING val = |SET_ROW_NO_OBJECT - the row { row } of { table } takes a JSON object of column values, not: { lv_json }|.
    ENDIF.

    " every column is one edit, the way a user types a row in cell by cell -
    " the paths are checked before the first edit is queued
    lt_column = lo_row->members( `/` ).
    CLEAR temp62.
    lt_path = temp62.
    LOOP AT lt_column INTO lv_column.
      INSERT row_path( table  = table
                       row    = row
                       column = lv_column ) INTO TABLE lt_path.
    ENDLOOP.
    LOOP AT lt_column INTO lv_column.
      READ TABLE lt_path INTO lv_path INDEX sy-tabix.
      edit_add( path  = lv_path
                val   = lo_row->slice( |/{ lv_column }| )
                layer = layer ).
    ENDLOOP.
    result = me.

  ENDMETHOD.

  METHOD select_row.

    DATA temp63 TYPE string.
    IF selected = abap_true.
      temp63 = `true`.
    ELSE.
      temp63 = `false`.
    ENDIF.
    result = set_json( path  = row_path( table  = table
                                         row    = row
                                         column = column )
                       json  = temp63
                       layer = layer ).

  ENDMETHOD.

  METHOD close_layer.

    DATA lv_layer TYPE string.
    lv_layer = layer_check( layer ).

    " the frontend tears the slot down (actions/Slots, VIEW_SLOTS destroy)
    " and the model of a standalone layer dies with it - its unsent edits too
    layer_destroy( lv_layer ).
    IF lv_layer = /z2ui5/if_client=>cs_view-main.
      DELETE mt_edit WHERE model = /z2ui5/if_client=>cs_view-main. "#EC CI_SORTSEQ
    ENDIF.
    edits_prune( ).
    result = me.

  ENDMETHOD.

  METHOD click.

    DATA lv_model TYPE string.
      DATA temp64 LIKE sy-subrc.
        DATA temp65 TYPE string.
    lv_model = model_key( layer ).

    IF mv_check_events = abap_true.
      " a dialog is modal: nothing behind it can be clicked
      IF lv_model = /z2ui5/if_client=>cs_view-main.
        READ TABLE mt_layer WITH KEY layer = /z2ui5/if_client=>cs_view-popup TRANSPORTING NO FIELDS.
        temp64 = sy-subrc.
      ENDIF.
      IF lv_model = /z2ui5/if_client=>cs_view-main
          AND temp64 = 0. "#EC CI_SORTSEQ
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
          EXPORTING val = |EVENT_NOT_REACHABLE - event { event } of the main view cannot be clicked while a popup is open|.
      ENDIF.
      IF check_event_exists( event = event
                             layer = layer ) = abap_false.
        IF layer IS NOT INITIAL.
          temp65 = to_upper( layer ).
        ELSE.
          temp65 = layer_top( ).
        ENDIF.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
          EXPORTING
            val = |EVENT_NOT_WIRED - event { event } is not wired in layer { temp65 }; | &&
                  |wired: { concat_lines_of( table = get_events( layer )
                                             sep   = `, ` ) }|.
      ENDIF.
    ENDIF.

    roundtrip( event = event
               t_arg = t_arg
               timer = timer
               model = lv_model ).
    result = me.

  ENDMETHOD.

  METHOD leave.

    result = click( event = /z2ui5/if_ui5_types=>cs_event_nav_app_leave
                    layer = layer ).

  ENDMETHOD.

  METHOD tick.

    IF ms_timer-event IS INITIAL.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING val = `TICK_NO_TIMER - no timer runs: none was armed (START_TIMER), a one-shot timer is spent, or STOP_TIMER or a navigation ended it`.
    ENDIF.

    " the frontend fires the tick from its MAIN view (ViewOps armTimer)
    roundtrip( event = ms_timer-event
               timer = abap_true
               model = /z2ui5/if_client=>cs_view-main ).
    result = me.

  ENDMETHOD.

  METHOD layer_check.

    " one of the five view slots, upper case
    DATA lv_layer TYPE string.
    lv_layer = layer.
    lv_layer = condense( lv_layer ).
    result = to_upper( lv_layer ).
    IF result <> /z2ui5/if_client=>cs_view-main
        AND result <> /z2ui5/if_client=>cs_view-nested
        AND result <> /z2ui5/if_client=>cs_view-nested2
        AND result <> /z2ui5/if_client=>cs_view-popup
        AND result <> /z2ui5/if_client=>cs_view-popover.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING val = |LAYER_UNKNOWN - { lv_layer } is no view layer; layers: MAIN, NEST, NEST2, POPUP, POPOVER|.
    ENDIF.

  ENDMETHOD.

  METHOD model_key.
      DATA temp66 LIKE sy-subrc.

    " the model a layer edits and sends: a popup and a popover own one, the
    " nested views share the MAIN model (View1 _pickModelForRoundtrip)
    IF layer IS INITIAL.
      result = layer_top( ).
    ELSE.
      result = layer_check( layer ).
      " MAIN is always addressable - a resumed session without state has
      " the draft's model but no layer
      IF result <> /z2ui5/if_client=>cs_view-main.
        READ TABLE mt_layer WITH KEY layer = result TRANSPORTING NO FIELDS.
        temp66 = sy-subrc.
      ENDIF.
      IF result <> /z2ui5/if_client=>cs_view-main AND NOT temp66 = 0. "#EC CI_SORTSEQ
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
          EXPORTING val = |LAYER_NOT_OPEN - layer { result } is not open; open: { layer_top( ) }|.
      ENDIF.
    ENDIF.

    IF result <> /z2ui5/if_client=>cs_view-popup AND result <> /z2ui5/if_client=>cs_view-popover.
      result = /z2ui5/if_client=>cs_view-main.
    ENDIF.

  ENDMETHOD.

  METHOD edit_add.

    " the path as the frontend records it (/A/0/B), from the names an app
    " author wrote - upper case, empty segments dropped
    TYPES temp2 TYPE STANDARD TABLE OF string WITH DEFAULT KEY.
DATA lt_seg TYPE temp2.
    DATA lv_path TYPE string.
    DATA lv_model TYPE string.
    DATA temp67 TYPE /z2ui5/cl_frontend_sim=>ty_s_edit.
    SPLIT conv_name_to_path( path ) AT `/` INTO TABLE lt_seg.
    DELETE lt_seg WHERE table_line IS INITIAL.
    IF lt_seg IS INITIAL.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING val = `SET_PATH_EMPTY - a model path names at least the bound attribute`.
    ENDIF.
    lv_path = |/{ concat_lines_of( table = lt_seg
                                         sep   = `/` ) }|.

    lv_model = model_key( layer ).

    " a later edit of the same path replaces the earlier one and is applied
    " after every edit before it - the order the browser's model saw them in
    DELETE mt_edit WHERE model = lv_model AND path = lv_path. "#EC CI_SORTSEQ
    CLEAR temp67.
    temp67-model = lv_model.
    temp67-path = lv_path.
    temp67-val = val.
    INSERT temp67 INTO TABLE mt_edit.

  ENDMETHOD.

  METHOD edits_prune.

    " the model of a closed popup or popover is gone, and its edits with it
    DATA temp68 LIKE sy-subrc.
    DATA temp69 LIKE sy-subrc.
    READ TABLE mt_layer WITH KEY layer = /z2ui5/if_client=>cs_view-popup TRANSPORTING NO FIELDS.
    temp68 = sy-subrc.
    IF NOT temp68 = 0. "#EC CI_SORTSEQ
      DELETE mt_edit WHERE model = /z2ui5/if_client=>cs_view-popup. "#EC CI_SORTSEQ
    ENDIF.
    READ TABLE mt_layer WITH KEY layer = /z2ui5/if_client=>cs_view-popover TRANSPORTING NO FIELDS.
    temp69 = sy-subrc.
    IF NOT temp69 = 0. "#EC CI_SORTSEQ
      DELETE mt_edit WHERE model = /z2ui5/if_client=>cs_view-popover. "#EC CI_SORTSEQ
    ENDIF.

  ENDMETHOD.

  METHOD delta_build.

    DATA lt_path TYPE string_table.
    DATA lt_whole TYPE string_table.
    DATA lv_attr TYPE string.
    DATA lo_data TYPE REF TO /z2ui5/if_ui5_ajs.
    DATA ls_edit LIKE LINE OF mt_edit.
    DATA lv_model TYPE string.
        DATA lv_path LIKE LINE OF lt_path.
          TYPES temp3 TYPE STANDARD TABLE OF string WITH DEFAULT KEY.
DATA lt_seg TYPE temp3.
          DATA lv_attr_path TYPE string.
          DATA lt_step TYPE /z2ui5/cl_frontend_sim=>ty_t_step.
          DATA temp70 LIKE sy-subrc.
          DATA lv_node LIKE lv_attr_path.
          DATA lv_model_path LIKE lv_attr_path.
          DATA ls_step LIKE LINE OF lt_step.
            DATA lv_field TYPE string.
            DATA temp71 LIKE sy-subrc.
        DATA lx TYPE REF TO cx_root.

    CLEAR: delta, data.
    LOOP AT mt_edit INTO ls_edit WHERE model = model. "#EC CI_SORTSEQ
      INSERT ls_edit-path INTO TABLE lt_path.
    ENDLOOP.
    IF lt_path IS INITIAL.
      RETURN.
    ENDIF.

    " the model the firing layer holds, with every edit applied - the
    " browser writes an edit into its model the moment it happens, and
    " builds the delta from that model (View1 eB, Lib.buildDeltaFromPaths)
    lv_model = model_of_layer( model ).
    IF lv_model IS INITIAL AND model = /z2ui5/if_client=>cs_view-main.
      lv_model = mv_model_last.
    ENDIF.

    TRY.
        IF lv_model IS INITIAL.
          lo_data = /z2ui5/cl_ui5_ajs=>create_empty( ).
        ELSE.
          lo_data = /z2ui5/cl_ui5_ajs=>parse( lv_model ).
        ENDIF.
        LOOP AT mt_edit INTO ls_edit WHERE model = model. "#EC CI_SORTSEQ
          lo_data->set( iv_path         = json_path( json = lo_data
                                                     path = ls_edit-path )
                        iv_val          = ls_edit-val
                        iv_ignore_empty = abap_false ).
        ENDLOOP.
        data = lo_data->stringify( ).

        delta = /z2ui5/cl_ui5_ajs=>create_empty( ).
        LOOP AT lt_path INTO lv_path.
          SPLIT lv_path AT `/` INTO TABLE lt_seg.
          DELETE lt_seg WHERE table_line IS INITIAL.
          READ TABLE lt_seg INTO lv_attr INDEX 1.
          DELETE lt_seg INDEX 1.
          lv_attr_path = |/{ lv_attr }|.

          lt_step = delta_steps( lt_seg ).
          IF lt_step IS INITIAL.
            " a scalar, a structure, an array, a table inside a structure:
            " the whole attribute - a superset of every delta of it
            delta_copy( from      = lo_data
                        from_path = lv_attr_path
                        to        = delta
                        to_path   = lv_attr_path ).
            INSERT lv_attr_path INTO TABLE lt_whole.
            CONTINUE.
          ENDIF.
          READ TABLE lt_whole WITH KEY table_line = lv_attr_path TRANSPORTING NO FIELDS.
          temp70 = sy-subrc.
          IF temp70 = 0. "#EC CI_SORTSEQ
            CONTINUE.
          ENDIF.

          " a table cell: { TAB: { __delta: { row: { COL: value } } } },
          " one level deeper per nested table
          lv_node = lv_attr_path.
          lv_model_path = lv_attr_path.
          LOOP AT lt_step INTO ls_step.
            lv_field = |{ lv_node }/__delta/{ ls_step-row }/{ ls_step-field }|.
            lv_model_path = |{ lv_model_path }/{ ls_step-row }/{ ls_step-field }|.
            IF ls_step-leaf = abap_true.
              " the leaf replaces a nested delta queued for the same field
              delta_copy( from      = lo_data
                          from_path = json_path( json = lo_data
                                                 path = lv_model_path )
                          to        = delta
                          to_path   = lv_field ).
              INSERT lv_field INTO TABLE lt_whole.
              EXIT.
            ENDIF.
            " a whole sub-table queued by another path covers this edit
            READ TABLE lt_whole WITH KEY table_line = lv_field TRANSPORTING NO FIELDS.
            temp71 = sy-subrc.
            IF temp71 = 0. "#EC CI_SORTSEQ
              EXIT.
            ENDIF.
            lv_node = lv_field.
          ENDLOOP.
        ENDLOOP.

      CATCH cx_root INTO lx.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error EXPORTING val = lx.
    ENDTRY.

  ENDMETHOD.

  METHOD delta_copy.

    " a value the model does not hold is undefined in the browser - the key
    " is left out of the delta
    DATA lo_val TYPE REF TO /z2ui5/if_ui5_ajs.
    lo_val = from->slice( from_path ).
    IF lo_val IS BOUND.
      to->set( iv_path         = to_path
               iv_val          = lo_val
               iv_ignore_empty = abap_false ).
    ELSE.
      to->delete( to_path ).
    ENDIF.

  ENDMETHOD.

  METHOD delta_steps.

    " Lib.js parseDeltaSteps: row/field pairs, a numeric row followed by a
    " non-numeric field; the last field is the leaf, every other one a
    " nested table. Any other shape answers no steps
    DATA lv_row TYPE string.
    DATA lv_field TYPE string.
    DATA lv_next TYPE string.
    DATA lv_index TYPE i VALUE 1.
    DATA lv_index_field TYPE i.

    DATA lv_count TYPE i.
        DATA temp72 TYPE /z2ui5/cl_frontend_sim=>ty_s_step.
      DATA temp73 TYPE /z2ui5/cl_frontend_sim=>ty_s_step.
    lv_count = lines( t_seg ).
    WHILE lv_index <= lv_count.
      CLEAR: lv_row, lv_field, lv_next.
      READ TABLE t_seg INTO lv_row INDEX lv_index.
      lv_index_field = lv_index + 1.
      READ TABLE t_seg INTO lv_field INDEX lv_index_field.
      IF lv_row IS INITIAL OR lv_row CN `0123456789` OR lv_field IS INITIAL OR lv_field CO `0123456789`.
        CLEAR result.
        RETURN.
      ENDIF.
      lv_index = lv_index + 2.
      READ TABLE t_seg INTO lv_next INDEX lv_index.
      IF sy-subrc <> 0 OR lv_next CN `0123456789`.
        CLEAR temp72.
        temp72-row = lv_row.
        temp72-field = lv_field.
        temp72-leaf = abap_true.
        INSERT temp72 INTO TABLE result.
        RETURN.
      ENDIF.
      CLEAR temp73.
      temp73-row = lv_row.
      temp73-field = lv_field.
      INSERT temp73 INTO TABLE result.
    ENDWHILE.
    CLEAR result.

  ENDMETHOD.

  METHOD json_path.

    " a model path counts array indices from 0, an ajson path from 1
    DATA lv_index TYPE i.

    TYPES temp4 TYPE STANDARD TABLE OF string WITH DEFAULT KEY.
DATA lt_seg TYPE temp4.
    DATA lv_seg LIKE LINE OF lt_seg.
      DATA temp74 TYPE string.
      DATA lv_parent LIKE temp74.
    SPLIT path AT `/` INTO TABLE lt_seg.
    DELETE lt_seg WHERE table_line IS INITIAL.
    LOOP AT lt_seg INTO lv_seg.
      IF result IS INITIAL.
        temp74 = `/`.
      ELSE.
        temp74 = result.
      ENDIF.
      lv_parent = temp74.
      IF lv_seg CO `0123456789` AND json->get_node_type( lv_parent ) = /z2ui5/if_ui5_ajs_types=>node_type-array.
        lv_index = lv_seg.
        lv_index = lv_index + 1.
        lv_seg = |{ lv_index }|.
      ENDIF.
      result = |{ result }/{ lv_seg }|.
    ENDLOOP.
    IF result IS INITIAL.
      result = `/`.
    ENDIF.

  ENDMETHOD.

  METHOD json_parse_value.

    " any JSON value, a scalar included - wrapped, so the parser always
    " reads an object; unbound when it is none
    DATA lv_json TYPE string.
        DATA lo_wrap TYPE REF TO /z2ui5/cl_ui5_ajs.
    lv_json = json.
    TRY.
        lo_wrap = /z2ui5/cl_ui5_ajs=>parse( |\{"v":{ lv_json }\}| ).
        IF lines( lo_wrap->members( `/` ) ) = 1.
          result = lo_wrap->slice( `/v` ).
        ENDIF.
      CATCH cx_root.
        CLEAR result.
    ENDTRY.

  ENDMETHOD.

  METHOD json_of_string.

    DATA lv_value TYPE string.
        DATA lx TYPE REF TO cx_root.
    lv_value = value.
    TRY.
        result = /z2ui5/cl_ui5_ajs=>create_empty( ).
        result->set( iv_path         = `/`
                     iv_val          = lv_value
                     iv_ignore_empty = abap_false ).
      CATCH cx_root INTO lx.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error EXPORTING val = lx.
    ENDTRY.

  ENDMETHOD.

  METHOD row_path.

    DATA lv_column TYPE string.

    " the frontend's model path of a cell: rows count from 0 there
    IF row < 1.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING val = |SET_CELL_ROW_INVALID - row { row } of { table }, rows count from 1|.
    ENDIF.
    lv_column = column.
    result = |{ conv_name_to_path( table ) }/{ row - 1 }/{ condense( lv_column ) }|.

  ENDMETHOD.

  METHOD set_check_events.

    mv_check_events = val.
    result = me.

  ENDMETHOD.

  METHOD roundtrip.

    DATA lo_delta TYPE REF TO /z2ui5/if_ui5_ajs.
    DATA lv_data TYPE string.
    DATA lv_request TYPE string.
        DATA lv_response TYPE string.
        DATA lx TYPE REF TO cx_root.
      DATA lr_layer TYPE REF TO /z2ui5/cl_frontend_sim=>ty_s_layer.
    DATA ls_key_before LIKE ms_app_key.
    DATA lv_app_before LIKE mv_app.
    DATA lo_prev LIKE mo_app_last.
    delta_build( EXPORTING model = model
                 IMPORTING delta = lo_delta
                           data  = lv_data ).
    lv_request = build_request( event       = event
                                      search      = search
                                      hash        = hash
                                      route_app   = route_app
                                      route_draft = route_draft
                                      timer       = timer
                                      t_arg       = t_arg
                                      delta       = lo_delta ).
    mv_req_json = lv_request.

    " one roundtrip through the framework's released headless entry: it
    " keeps the handler of a sticky app and creates a fresh one otherwise,
    " the same distinction z2ui5_cl_ui5_http_handler makes, and on a failed
    " roundtrip of a sticky app it puts back the state it started with
    IF mo_tab IS NOT BOUND.
      CREATE OBJECT mo_tab.
    ENDIF.
    TRY.
        lv_response = mo_tab->request( body = lv_request
                                             app  = app ).
      CATCH cx_root INTO lx.
        " the framework does not render app exceptions here (that is the
        " http handler's job) - surface the real text to the caller
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error EXPORTING val = lx.
    ENDTRY.

    " the values that went out stay in the model of the layer that sent them,
    " as in the browser - a response that carries no model (the backend's
    " is unchanged against what the client holds) leaves them there
    IF lv_data IS NOT INITIAL.
      READ TABLE mt_layer REFERENCE INTO lr_layer WITH KEY layer = model. "#EC CI_SORTSEQ
      IF sy-subrc = 0.
        lr_layer->model = lv_data.
      ELSEIF model = /z2ui5/if_client=>cs_view-main.
        mv_model_last = lv_data.
      ENDIF.
    ENDIF.

    " who answered before, for telling whether this roundtrip navigated
    ls_key_before = ms_app_key.
    lv_app_before = mv_app.
    lo_prev = mo_app_last.

    parse_response( lv_response ).

    mo_app_last = mo_tab->get_app( ).
    ms_app_key  = app_key( mo_app_last ).
    " the navigation first: it ends the timer the response of the app
    " navigated to may arm again
    nav_detect( key_before = ls_key_before
                app_before = lv_app_before
                prev       = lo_prev ).
    timer_read( ).

    " the sent edits are done; the edits of another model wait for an event
    " of their own layer - as long as that layer is open
    DELETE mt_edit WHERE model = model. "#EC CI_SORTSEQ
    edits_prune( ).

  ENDMETHOD.

  METHOD build_request.
        DATA temp75 TYPE REF TO /z2ui5/if_ui5_ajs.
        DATA lo_req LIKE temp75.
        DATA lx TYPE REF TO cx_root.

    TRY.
        temp75 ?= /z2ui5/cl_ui5_ajs=>create_empty( ).
        lo_req = temp75.

        IF mv_id IS NOT INITIAL.
          lo_req->set( iv_path = `/value/S_FRONT/ID`
                       iv_val  = mv_id ).
        ENDIF.

        IF event IS NOT INITIAL.
          lo_req->set( iv_path = `/value/S_FRONT/EVENT`
                       iv_val  = event ).
        ENDIF.

        lo_req->set( iv_path = `/value/S_FRONT/ORIGIN`
                     iv_val  = `SIMULATOR` ).
        lo_req->set( iv_path = `/value/S_FRONT/PATHNAME`
                     iv_val  = `/sim` ).

        IF search IS NOT INITIAL.
          lo_req->set( iv_path = `/value/S_FRONT/SEARCH`
                       iv_val  = search ).
        ENDIF.

        IF hash IS NOT INITIAL.
          lo_req->set( iv_path = `/value/S_FRONT/HASH`
                       iv_val  = hash ).
        ENDIF.

        " the route travels only with an app start - a request that
        " continues a draft names none (Server.js roundtrip)
        IF mv_id IS INITIAL AND route_app IS NOT INITIAL.
          lo_req->set( iv_path = `/value/S_FRONT/ROUTE/APP`
                       iv_val  = route_app ).
          IF route_draft IS NOT INITIAL.
            lo_req->set( iv_path = `/value/S_FRONT/ROUTE/DRAFT`
                         iv_val  = route_draft ).
          ENDIF.
        ENDIF.

        IF timer = abap_true AND event IS NOT INITIAL.
          lo_req->set_boolean( iv_path = `/value/S_FRONT/TIMER`
                               iv_val  = abap_true ).
        ENDIF.

        IF t_arg IS NOT INITIAL.
          lo_req->set( iv_path = `/value/S_FRONT/T_EVENT_ARG`
                       iv_val  = t_arg ).
        ENDIF.

        IF delta IS BOUND.
          lo_req->set( iv_path = `/value/MODEL`
                       iv_val  = delta ).
        ENDIF.

        result = lo_req->stringify( ).

      CATCH cx_root INTO lx.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error EXPORTING val = lx.
    ENDTRY.

  ENDMETHOD.

  METHOD parse_response.

    DATA lo_resp TYPE REF TO /z2ui5/if_ui5_ajs.
        DATA lx TYPE REF TO cx_root.
    DATA temp54 TYPE xsdboolean.
    DATA lv_app TYPE string.
    DATA lv_model_present TYPE abap_bool.
    DATA lv_model TYPE string.
    DATA temp14 TYPE string_table.
    DATA temp76 LIKE temp14.
    DATA lv_slot LIKE LINE OF temp76.
      DATA temp77 LIKE LINE OF mt_layer.
      DATA lr_layer LIKE REF TO temp77.
    DATA lv_index TYPE i.
      DATA lv_path TYPE string.

    TRY.
        lo_resp = /z2ui5/cl_ui5_ajs=>parse( json ).
      CATCH cx_root INTO lx.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error EXPORTING val = lx.
    ENDTRY.

    " the frontend refuses a wire it was not written for (Server.js), and so
    " does this simulator - a response WITHOUT the field is let through
    IF lo_resp->exists( `/S_FRONT/PROTOCOL` ) = abap_true
        AND lo_resp->get_integer( `/S_FRONT/PROTOCOL` ) <> c_protocol.
      RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error
        EXPORTING
          val = |PROTOCOL_MISMATCH - the backend speaks wire protocol { lo_resp->get_integer( `/S_FRONT/PROTOCOL` ) }, | &&
                |this simulator reads { c_protocol }|.
    ENDIF.

    mv_resp_json = json.
    mv_roundtrip = mv_roundtrip + 1.
    CLEAR mt_action.
    CLEAR ms_nav.
    ms_nav-routing = ms_nav-routing.

    mv_id = lo_resp->get_string( `/S_FRONT/ID` ).

    " every navigation hop takes the standalone layers down - or replaces
    " them with what the app reached displays (z2ui5_cl_ui5_action=>
    " prepare_app_stack): both slots are in VIEWS
    temp54 = boolc( lo_resp->exists( |/S_FRONT/VIEWS/{ /z2ui5/if_client=>cs_view-popup }| ) = abap_true
AND lo_resp->exists( |/S_FRONT/VIEWS/{ /z2ui5/if_client=>cs_view-popover }| ) = abap_true ).
    mv_views_hop = temp54.

    " The class that answered. An app switch does not take the standalone
    " layers down here: the backend says so itself, as the teardown of POPUP
    " and POPOVER in VIEWS (protocol 3) - it also sees a hop to another
    " instance of the same class, which the class name does not show
    lv_app = lo_resp->get_string( `/S_FRONT/APP` ).
    IF lv_app IS NOT INITIAL.
      mv_app = lv_app.
    ENDIF.

    " An unchanged model is not sent at all; a display builds its layer with
    " the response's model, an empty one when the key is missing
    lv_model_present = lo_resp->exists( `/MODEL` ).
    lv_model = `{}`.
    IF lv_model_present = abap_true.
      TRY.
          lv_model = lo_resp->slice( `/MODEL` )->stringify( ).
        CATCH cx_root INTO lx.
          RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error EXPORTING val = lx.
      ENDTRY.
      mv_model_last = lv_model.
    ENDIF.

    " Phase 1: VIEWS - one entry per slot the response changes, applied in
    " slot order whatever order the keys came in (View1 _applyViews): a
    " nested view goes into MAIN, and a popup opens over the new screen
    CLEAR temp14.
    INSERT /z2ui5/if_client=>cs_view-main INTO TABLE temp14.
    INSERT /z2ui5/if_client=>cs_view-nested INTO TABLE temp14.
    INSERT /z2ui5/if_client=>cs_view-nested2 INTO TABLE temp14.
    INSERT /z2ui5/if_client=>cs_view-popup INTO TABLE temp14.
    INSERT /z2ui5/if_client=>cs_view-popover INTO TABLE temp14.
    temp76 = temp14.
    LOOP AT temp76 INTO lv_slot.
      parse_view( resp  = lo_resp
                  slot  = lv_slot
                  model = lv_model ).
    ENDLOOP.

    " A MODEL key IS the model push: into every open layer that owns a model
    " and belongs to the app that answered (Slots updateModelIfRequired) -
    " a popup of a called app does not receive the caller's model, nor the
    " other way round. A layer built in this response already holds it
    IF lv_model_present = abap_true.
      LOOP AT mt_layer REFERENCE INTO lr_layer
           WHERE layer = /z2ui5/if_client=>cs_view-main
              OR layer = /z2ui5/if_client=>cs_view-popup
              OR layer = /z2ui5/if_client=>cs_view-popover.  "#EC CI_SORTSEQ
        IF lr_layer->app IS INITIAL OR lr_layer->app = mv_app.
          lr_layer->model = lv_model.
        ENDIF.
      ENDLOOP.
    ENDIF.

    " Phase 2: NAV - the URL intent, one options object (Router.sync)
    IF lo_resp->exists( `/S_FRONT/NAV` ) = abap_true.
      parse_nav( resp = lo_resp
                 path = `/S_FRONT/NAV` ).
    ENDIF.

    " Phase 3: ACTIONS - what the app queued, run after rendering
    lv_index = 1.
    DO.
      lv_path = |/S_FRONT/ACTIONS/{ lv_index }|.
      IF lo_resp->exists( lv_path ) = abap_false.
        EXIT.
      ENDIF.
      parse_custom_action( resp = lo_resp
                           path = lv_path ).
      lv_index = lv_index + 1.
    ENDDO.

  ENDMETHOD.

  METHOD parse_view.

    " { XML, OPT? } displays a view into the slot, { DESTROY: true } takes
    " it down - see z2ui5_cl_ui5_frontend=>slots_serialize
    DATA lv_path TYPE string.
    DATA lv_opt TYPE string.
    DATA lv_anchor TYPE string.
      DATA temp55 TYPE xsdboolean.
    lv_path = |/S_FRONT/VIEWS/{ slot }|.
    IF resp->exists( lv_path ) = abap_false.
      RETURN.
    ENDIF.

    IF resp->get_boolean( |{ lv_path }/DESTROY| ) = abap_true.
      layer_destroy( slot ).
      RETURN.
    ENDIF.

    IF resp->exists( |{ lv_path }/XML| ) = abap_false.
      RETURN.
    ENDIF.

    lv_opt = |{ lv_path }/OPT|.
    lv_anchor = resp->get_string( |{ lv_opt }/openById| ).
    IF lv_anchor IS INITIAL.
      lv_anchor = resp->get_string( |{ lv_opt }/id| ).
    ENDIF.

    IF slot = /z2ui5/if_client=>cs_view-main.
      temp55 = boolc( resp->get_boolean( |{ lv_opt }/navBack| ) = abap_true
OR resp->get_boolean( |{ lv_opt }/transitionBack| ) = abap_true ).
      ms_nav-nav_back   = temp55.
      ms_nav-transition = resp->get_string( |{ lv_opt }/transition| ).
    ENDIF.

    layer_display( layer     = slot
                   xml       = resp->get_string( |{ lv_path }/XML| )
                   model     = model
                   anchor_id = lv_anchor ).

  ENDMETHOD.

  METHOD parse_nav.

    ms_nav-set_app_state_active  = resp->get_boolean( |{ path }/setAppStateActive| ).
    ms_nav-check_nav_app_call    = resp->get_boolean( |{ path }/checkNavAppCall| ).
    ms_nav-set_push_state        = resp->get_string( |{ path }/setPushState| ).
    ms_nav-hash_replace          = resp->get_string( |{ path }/setHashReplace| ).
    ms_nav-set_nav_routing       = resp->get_string( |{ path }/setNavRouting| ).
    ms_nav-set_hash_event        = resp->get_string( |{ path }/setHashEvent| ).
    ms_nav-nav_app_call_prev_app = resp->get_string( |{ path }/navAppCallPrevApp| ).
    ms_nav-nav_app_call_prev_id  = resp->get_string( |{ path }/navAppCallPrevId| ).

    " the mode stays with the frontend until another one is sent
    IF ms_nav-set_nav_routing IS NOT INITIAL.
      ms_nav-routing = ms_nav-set_nav_routing.
    ENDIF.

  ENDMETHOD.

  METHOD parse_custom_action.

    DATA temp78 TYPE ty_s_action.
    DATA ls_action LIKE temp78.
      FIELD-SYMBOLS <temp79> LIKE LINE OF ls_action-t_arg.
      DATA temp80 LIKE sy-tabix.
    DATA lv_target LIKE ls_action-name.
    DATA lv_offset TYPE i.
    DATA lv_method TYPE string.
    DATA lv_text TYPE string.
    DATA lv_opt TYPE string.
        DATA temp81 TYPE REF TO /z2ui5/if_ui5_ajs.
        DATA lo_opt LIKE temp81.
        DATA temp82 TYPE string.
    CLEAR temp78.
    temp78-t_arg = json_args( resp = resp path = path ).
    ls_action = temp78.
    TRY.
        ls_action-json = resp->slice( path )->stringify( ).
      CATCH cx_root ##NO_HANDLER.
    ENDTRY.
    IF ls_action-t_arg IS NOT INITIAL.
      temp80 = sy-tabix.
      READ TABLE ls_action-t_arg INDEX 1 ASSIGNING <temp79>.
      sy-tabix = temp80.
      IF sy-subrc <> 0.
        ASSERT 1 = 0.
      ENDIF.
      ls_action-name = <temp79>.
      DELETE ls_action-t_arg INDEX 1.
    ENDIF.
    INSERT ls_action INTO TABLE mt_action.

    " the whitelisted global calls - written by the framework directly
    " ([ MESSAGE_TOAST, show, text, opt? ]) or by the app through
    " cs_event-control_global ([ CONTROL_GLOBAL, MESSAGE_BOX, error, ... ])
    lv_target = ls_action-name.
    lv_offset = 0.
    IF lv_target = /z2ui5/if_client=>cs_event-control_global.
      " the arguments of the global call start one position later
      lv_target = resp->get_string( |{ path }/2| ).
      lv_offset = 1.
    ENDIF.

    lv_method = resp->get_string( |{ path }/{ 2 + lv_offset }| ).
    lv_text   = resp->get_string( |{ path }/{ 3 + lv_offset }| ).
    lv_opt    = |{ path }/{ 4 + lv_offset }|.

    CASE lv_target.

      WHEN /z2ui5/if_ui5_types=>cs_global_target-message_toast
        OR /z2ui5/if_ui5_types=>cs_global_target-message_box.
        IF resp->get_node_type( lv_opt ) = /z2ui5/if_ui5_ajs_types=>node_type-object.
          temp81 = resp->slice( lv_opt ).
        ELSE.
          CLEAR temp81.
        ENDIF.
        lo_opt = temp81.
        IF lv_target = /z2ui5/if_ui5_types=>cs_global_target-message_toast.
          temp82 = `toast`.
        ELSE.
          temp82 = `box`.
        ENDIF.
        message_add( source = temp82
                     method = lv_method
                     text   = lv_text
                     opt    = lo_opt ).

      WHEN /z2ui5/if_ui5_types=>cs_slot_action-target.
        " popup_close / popover_close queued as a follow-up action
        IF lv_method = /z2ui5/if_ui5_types=>cs_slot_action-destroy.
          layer_destroy( lv_text ).
        ENDIF.

    ENDCASE.

  ENDMETHOD.

  METHOD json_args.

    DATA lv_index TYPE i.
      DATA lv_path TYPE string.
      DATA lv_type TYPE /z2ui5/if_ui5_ajs_types=>ty_node_type.
    lv_index = 1.
    DO.
      lv_path = |{ path }/{ lv_index }|.
      lv_type = resp->get_node_type( lv_path ).
      IF lv_type IS INITIAL.
        EXIT.
      ENDIF.
      IF lv_type = /z2ui5/if_ui5_ajs_types=>node_type-object OR lv_type = /z2ui5/if_ui5_ajs_types=>node_type-array.
        TRY.
            INSERT resp->slice( lv_path )->stringify( ) INTO TABLE result.
          CATCH cx_root.
            INSERT `` INTO TABLE result.
        ENDTRY.
      ELSE.
        INSERT resp->get_string( lv_path ) INTO TABLE result.
      ENDIF.
      lv_index = lv_index + 1.
    ENDDO.

  ENDMETHOD.

  METHOD message_add.

    DATA temp83 TYPE ty_s_message.
    DATA ls_message LIKE temp83.
    DATA temp84 TYPE /z2ui5/cl_frontend_sim=>ty_s_message-type.
    CLEAR temp83.
    temp83-roundtrip = mv_roundtrip.
    temp83-source = source.
    temp83-method = to_lower( method ).
    temp83-text = text.
    ls_message = temp83.

    " sap.m.MessageBox display methods - a toast carries no severity
    CASE ls_message-method.
      WHEN `error`.
        temp84 = `error`.
      WHEN `warning`.
        temp84 = `warning`.
      WHEN `success`.
        temp84 = `success`.
      WHEN OTHERS.
        temp84 = `info`.
    ENDCASE.
    ls_message-type = temp84.

    IF opt IS BOUND.
      ls_message-title   = opt->get_string( `/title` ).
      ls_message-details = opt->get_string( `/details` ).
    ENDIF.

    INSERT ls_message INTO TABLE mt_message.

  ENDMETHOD.

  METHOD layer_display.
    DATA temp85 TYPE /z2ui5/cl_frontend_sim=>ty_s_layer.
    DATA temp16 TYPE /z2ui5/cl_frontend_sim=>ty_s_layer-model.

    " a display REPLACES the layer (actions/Slots). A new MAIN view is a new
    " screen: the nested views die with the control tree they were inserted
    " into, the standalone layers are taken down with it (displayMain) - a
    " popup the same response opens comes later in slot order and still opens
    IF layer = /z2ui5/if_client=>cs_view-main.
      DELETE mt_layer WHERE layer <> /z2ui5/if_client=>cs_view-main. "#EC CI_SORTSEQ
    ENDIF.
    layer_destroy( layer ).

    " a nested view owns no model - it inherits the MAIN one (model_of_layer)
    CLEAR temp85.
    temp85-layer = layer.
    temp85-xml = xml.
    IF layer <> /z2ui5/if_client=>cs_view-nested AND layer <> /z2ui5/if_client=>cs_view-nested2.
      temp16 = model.
    ELSE.
      CLEAR temp16.
    ENDIF.
    temp85-model = temp16.
    temp85-app = mv_app.
    temp85-anchor_id = anchor_id.
    temp85-roundtrip = mv_roundtrip.
    INSERT temp85 INTO TABLE mt_layer.

  ENDMETHOD.

  METHOD layer_destroy.

    DELETE mt_layer WHERE layer = layer. "#EC CI_SORTSEQ

    " the nested views live in the MAIN control tree and go down with it
    IF layer = /z2ui5/if_client=>cs_view-main.
      DELETE mt_layer WHERE layer = /z2ui5/if_client=>cs_view-nested
                         OR layer = /z2ui5/if_client=>cs_view-nested2. "#EC CI_SORTSEQ
    ENDIF.

  ENDMETHOD.

  METHOD layer_top.

    DATA temp17 TYPE string_table.
    DATA temp86 LIKE temp17.
    DATA lv_layer LIKE LINE OF temp86.
      DATA temp87 LIKE sy-subrc.
    CLEAR temp17.
    INSERT /z2ui5/if_client=>cs_view-popover INTO TABLE temp17.
    INSERT /z2ui5/if_client=>cs_view-popup INTO TABLE temp17.
    INSERT /z2ui5/if_client=>cs_view-main INTO TABLE temp17.
    temp86 = temp17.
    LOOP AT temp86 INTO lv_layer.
      READ TABLE mt_layer WITH KEY layer = lv_layer TRANSPORTING NO FIELDS.
      temp87 = sy-subrc.
      IF temp87 = 0. "#EC CI_SORTSEQ
        result = lv_layer.
        RETURN.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD layer_read.

    DATA lv_layer TYPE string.
    lv_layer = layer.
    lv_layer = to_upper( lv_layer ).
    READ TABLE mt_layer INTO result WITH KEY layer = lv_layer. "#EC CI_SORTSEQ
    IF sy-subrc <> 0.
      CLEAR result.
      RETURN.
    ENDIF.
    result-model = model_of_layer( lv_layer ).

  ENDMETHOD.

  METHOD model_of_layer.

    DATA lv_layer LIKE layer.
    DATA ls_layer TYPE /z2ui5/cl_frontend_sim=>ty_s_layer.
    lv_layer = layer.
    IF lv_layer = /z2ui5/if_client=>cs_view-nested OR lv_layer = /z2ui5/if_client=>cs_view-nested2.
      lv_layer = /z2ui5/if_client=>cs_view-main.
    ENDIF.
    READ TABLE mt_layer INTO ls_layer WITH KEY layer = lv_layer. "#EC CI_SORTSEQ
    IF sy-subrc = 0.
      result = ls_layer-model.
    ENDIF.

  ENDMETHOD.

  METHOD events_of_xml.

    " An event wire is .eB(['NAME', ...], args...) - or .eBP($event,cond,
    " ['NAME', ...]) for a prevent-default wire - with the name escaped as a
    " single-quoted JS literal (z2ui5_cl_ui5_srv_event=>get_event). The
    " attribute value is XML-escaped on top, which a hand-written view may
    " also apply to the apostrophes
    DATA lv_name TYPE string.

    DATA lv_xml LIKE xml.
    DATA lv_len TYPE i.
    DATA lv_off TYPE i.
      DATA lv_call TYPE i.
      DATA lv_open TYPE i.
      DATA lv_pos TYPE i.
        DATA lv_char TYPE string.
      DATA temp88 LIKE sy-subrc.
    lv_xml = xml.
    REPLACE ALL OCCURRENCES OF `&apos;` IN lv_xml WITH `'`.
    REPLACE ALL OCCURRENCES OF `&quot;` IN lv_xml WITH `"`.
    REPLACE ALL OCCURRENCES OF `&lt;` IN lv_xml WITH `<`.
    REPLACE ALL OCCURRENCES OF `&gt;` IN lv_xml WITH `>`.
    REPLACE ALL OCCURRENCES OF `&amp;` IN lv_xml WITH `&`.

    lv_len = strlen( lv_xml ).
    lv_off = 0.
    DO.
      IF lv_off >= lv_len.
        EXIT.
      ENDIF.
      lv_call = find( val = lv_xml
                            sub = `.eB`
                            off = lv_off ).
      IF lv_call < 0.
        EXIT.
      ENDIF.
      " .eB(['NAME' - the array opens right behind the parenthesis.
      " .eBP($event,cond,['NAME' - behind the two leading arguments, and
      " the condition may be an expression with parentheses of its own
      lv_open = find( val = lv_xml
                            sub = `['`
                            off = lv_call ).
      IF lv_open < 0.
        EXIT.
      ENDIF.
      IF lv_xml+lv_call(4) = `.eB(` AND lv_open <> lv_call + 4.
        lv_off = lv_call + 3.
        CONTINUE.
      ENDIF.

      CLEAR lv_name.
      lv_pos = lv_open + 2.
      WHILE lv_pos < lv_len.
        lv_char = substring( val = lv_xml
                                   off = lv_pos
                                   len = 1 ).
        IF lv_char = `\` AND lv_pos + 1 < lv_len.
          lv_pos = lv_pos + 1.
          lv_name = lv_name && substring( val = lv_xml
                                          off = lv_pos
                                          len = 1 ).
        ELSEIF lv_char = `'`.
          EXIT.
        ELSE.
          lv_name = lv_name && lv_char.
        ENDIF.
        lv_pos = lv_pos + 1.
      ENDWHILE.

      IF lv_name IS NOT INITIAL.
        READ TABLE ct_event WITH KEY table_line = lv_name TRANSPORTING NO FIELDS.
        temp88 = sy-subrc.
      ENDIF.
      IF lv_name IS NOT INITIAL AND NOT temp88 = 0. "#EC CI_SORTSEQ
        INSERT lv_name INTO TABLE ct_event.
      ENDIF.
      lv_off = lv_pos + 1.
    ENDDO.

  ENDMETHOD.

  METHOD check_event_exists.

    DATA lv_event TYPE string.
    DATA lt_event TYPE string_table.
    DATA temp89 LIKE sy-subrc.
    DATA temp56 TYPE xsdboolean.
    lv_event = event.
    lt_event = get_events( layer ).
    READ TABLE lt_event WITH KEY table_line = lv_event TRANSPORTING NO FIELDS.
    temp89 = sy-subrc.
    temp56 = boolc( temp89 = 0 ).
    result = temp56. "#EC CI_SORTSEQ

  ENDMETHOD.

  METHOD layers_of_active.

    " a dialog is modal and a popover sits on top of whatever opened it: the
    " user reaches the topmost layer only. The MAIN view comes with the
    " nested views inserted into it
    DATA temp90 TYPE string.
    DATA lv_top LIKE temp90.
    DATA temp91 TYPE string_table.
    DATA temp19 TYPE string_table.
    DATA temp1 TYPE string_table.
    IF layer IS INITIAL.
      temp90 = layer_top( ).
    ELSE.
      temp90 = layer_check( layer ).
    ENDIF.
    lv_top = temp90.
    IF lv_top = /z2ui5/if_client=>cs_view-nested OR lv_top = /z2ui5/if_client=>cs_view-nested2.
      lv_top = /z2ui5/if_client=>cs_view-main.
    ENDIF.
    CLEAR temp91.
    INSERT /z2ui5/if_client=>cs_view-main INTO TABLE temp91.
    INSERT /z2ui5/if_client=>cs_view-nested INTO TABLE temp91.
    INSERT /z2ui5/if_client=>cs_view-nested2 INTO TABLE temp91.
    CLEAR temp19.
    INSERT lv_top INTO TABLE temp19.
    IF lv_top = /z2ui5/if_client=>cs_view-main.
      temp1 = temp91.
    ELSE.
      temp1 = temp19.
    ENDIF.
    result = temp1.

  ENDMETHOD.

  METHOD get_events.

    DATA temp93 TYPE string_table.
    DATA lv_layer LIKE LINE OF temp93.
    temp93 = layers_of_active( layer ).
    LOOP AT temp93 INTO lv_layer.
      events_of_xml( EXPORTING xml      = layer_read( lv_layer )-xml
                     CHANGING  ct_event = result ).
    ENDLOOP.

  ENDMETHOD.

  METHOD get_ids.

    DATA temp94 TYPE string_table.
    DATA lv_layer LIKE LINE OF temp94.
    temp94 = layers_of_active( layer ).
    LOOP AT temp94 INTO lv_layer.
      ids_of_xml( EXPORTING xml   = layer_read( lv_layer )-xml
                  CHANGING  ct_id = result ).
    ENDLOOP.

  ENDMETHOD.

  METHOD check_id_exists.

    DATA lv_id TYPE string.
    DATA lt_id TYPE string_table.
    DATA temp95 LIKE sy-subrc.
    DATA temp57 TYPE xsdboolean.
    lv_id = id.
    lt_id = get_ids( layer ).
    READ TABLE lt_id WITH KEY table_line = lv_id TRANSPORTING NO FIELDS.
    temp95 = sy-subrc.
    temp57 = boolc( temp95 = 0 ).
    result = temp57. "#EC CI_SORTSEQ

  ENDMETHOD.

  METHOD ids_of_xml.

    " An id is the attribute id="..." of a control tag - the ids the app
    " wrote (view->a( n = `id` v = ... )); the backend generates none. The
    " attribute is read off the XML text, not a DOM: a view is one long
    " line, and the attribute always starts with a blank before its name,
    " which keeps `width="..."` or `tooltipId="..."` out
    DATA lv_len TYPE i.
    DATA lv_off TYPE i.
      DATA lv_attr TYPE i.
      DATA lv_start TYPE i.
      DATA lv_end TYPE i.
      DATA lv_id TYPE string.
      DATA temp96 LIKE sy-subrc.
    lv_len = strlen( xml ).
    lv_off = 0.
    DO.
      IF lv_off >= lv_len.
        EXIT.
      ENDIF.
      lv_attr = find( val = xml
                            sub = ` id="`
                            off = lv_off ).
      IF lv_attr < 0.
        EXIT.
      ENDIF.
      lv_start = lv_attr + 5.
      lv_end = find( val = xml
                           sub = `"`
                           off = lv_start ).
      IF lv_end < 0.
        EXIT.
      ENDIF.
      lv_id = substring( val = xml
                               off = lv_start
                               len = lv_end - lv_start ).
      REPLACE ALL OCCURRENCES OF `&amp;` IN lv_id WITH `&`.
      IF lv_id IS NOT INITIAL.
        READ TABLE ct_id WITH KEY table_line = lv_id TRANSPORTING NO FIELDS.
        temp96 = sy-subrc.
      ENDIF.
      IF lv_id IS NOT INITIAL AND NOT temp96 = 0. "#EC CI_SORTSEQ
        INSERT lv_id INTO TABLE ct_id.
      ENDIF.
      lv_off = lv_end + 1.
    ENDDO.

  ENDMETHOD.

  METHOD get_view.

    DATA temp97 TYPE string.
    IF layer IS SUPPLIED.
      temp97 = layer.
    ELSE.
      temp97 = layer_top( ).
    ENDIF.
    result = layer_read( temp97 )-xml.

  ENDMETHOD.

  METHOD get_popup.
    result = layer_read( /z2ui5/if_client=>cs_view-popup )-xml.
  ENDMETHOD.

  METHOD get_popover.
    result = layer_read( /z2ui5/if_client=>cs_view-popover )-xml.
  ENDMETHOD.

  METHOD get_layer.
    result = layer_top( ).
  ENDMETHOD.

  METHOD get_layers.

    DATA temp21 TYPE string_table.
    DATA temp98 LIKE temp21.
    DATA lv_layer LIKE LINE OF temp98.
      DATA ls_layer TYPE /z2ui5/cl_frontend_sim=>ty_s_layer.
    CLEAR temp21.
    INSERT /z2ui5/if_client=>cs_view-main INTO TABLE temp21.
    INSERT /z2ui5/if_client=>cs_view-nested INTO TABLE temp21.
    INSERT /z2ui5/if_client=>cs_view-nested2 INTO TABLE temp21.
    INSERT /z2ui5/if_client=>cs_view-popup INTO TABLE temp21.
    INSERT /z2ui5/if_client=>cs_view-popover INTO TABLE temp21.
    temp98 = temp21.
    LOOP AT temp98 INTO lv_layer.
      ls_layer = layer_read( lv_layer ).
      IF ls_layer-layer IS NOT INITIAL.
        INSERT ls_layer INTO TABLE result.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD get_model.

    DATA temp99 TYPE string.
    DATA lv_layer LIKE temp99.
    DATA temp100 LIKE sy-subrc.
    IF layer IS SUPPLIED.
      temp99 = to_upper( layer ).
    ELSE.
      temp99 = layer_top( ).
    ENDIF.
    lv_layer = temp99.
    IF lv_layer IS NOT INITIAL.
      READ TABLE mt_layer WITH KEY layer = lv_layer TRANSPORTING NO FIELDS.
      temp100 = sy-subrc.
    ENDIF.
    IF lv_layer IS NOT INITIAL AND temp100 = 0. "#EC CI_SORTSEQ
      result = model_of_layer( lv_layer ).
    ELSEIF layer IS NOT SUPPLIED.
      result = mv_model_last.
    ENDIF.

  ENDMETHOD.

  METHOD get_value.

    DATA lv_path TYPE string.
    DATA temp101 TYPE string_table.
    DATA temp23 TYPE string.
    DATA lt_model LIKE temp101.
    DATA lv_model LIKE LINE OF lt_model.
          DATA temp103 TYPE REF TO /z2ui5/if_ui5_ajs.
          DATA lo_model LIKE temp103.
    lv_path = conv_name_to_path( name ).
    CLEAR temp101.
    IF layer IS SUPPLIED.
      temp23 = get_model( layer ).
    ELSE.
      temp23 = get_model( ).
    ENDIF.
    INSERT temp23 INTO TABLE temp101.
    lt_model = temp101.
    IF layer IS NOT SUPPLIED.
      INSERT mv_model_last INTO TABLE lt_model.
    ENDIF.

    LOOP AT lt_model INTO lv_model WHERE table_line IS NOT INITIAL.
      TRY.
          temp103 ?= /z2ui5/cl_ui5_ajs=>parse( lv_model ).
          lo_model = temp103.
          IF lo_model->exists( lv_path ) = abap_true.
            result = lo_model->get_string( lv_path ).
            RETURN.
          ENDIF.
        CATCH cx_root ##NO_HANDLER.
      ENDTRY.
    ENDLOOP.

  ENDMETHOD.

  METHOD get_message.

    " the last message of the LAST roundtrip - empty when it produced none.
    " READ TABLE, not a table expression in the condition: the 7.02 downport
    " hoists the expression in front of the IF, where the guard no longer
    " protects it from an empty table
    DATA ls_message TYPE /z2ui5/cl_frontend_sim=>ty_s_message.
    READ TABLE mt_message INTO ls_message INDEX lines( mt_message ).
    IF sy-subrc = 0 AND ls_message-roundtrip = mv_roundtrip.
      result = ls_message-text.
    ENDIF.

  ENDMETHOD.

  METHOD get_messages.
    DATA ls_message LIKE LINE OF mt_message.

    IF only_last = abap_false.
      result = mt_message.
      RETURN.
    ENDIF.

    LOOP AT mt_message INTO ls_message WHERE roundtrip = mv_roundtrip. "#EC CI_SORTSEQ
      INSERT ls_message INTO TABLE result.
    ENDLOOP.

  ENDMETHOD.

  METHOD check_view.

    DATA lt_name TYPE string_table.

    DATA temp104 TYPE /z2ui5/cl_frontend_sim=>ty_t_layer.
    DATA ls_layer LIKE LINE OF temp104.
      DATA lt_found TYPE string_table.
      DATA lv_found LIKE LINE OF lt_found.
        DATA temp105 LIKE LINE OF result.
    DATA temp106 TYPE /z2ui5/cl_frontend_sim=>ty_t_action.
    DATA ls_action LIKE LINE OF temp106.
    temp104 = get_layers( ).
    LOOP AT temp104 INTO ls_layer.
      lt_found = /z2ui5/cl_frontend_view=>check_xml( xml         = ls_layer-xml
                                                                 check_items = check_items ).
      LOOP AT lt_found INTO lv_found.
        temp105 = |{ ls_layer-layer }: { lv_found }|.
        INSERT temp105 INTO TABLE result.
      ENDLOOP.
    ENDLOOP.

    temp106 = get_actions( ).
    LOOP AT temp106 INTO ls_action.
      INSERT ls_action-name INTO TABLE lt_name.
    ENDLOOP.
    lt_found = /z2ui5/cl_frontend_view=>check_actions( lt_name ).
    INSERT LINES OF lt_found INTO TABLE result.

  ENDMETHOD.

  METHOD get_actions.
    result = mt_action.
  ENDMETHOD.

  METHOD get_nav.
    result = ms_nav.
  ENDMETHOD.

  METHOD get_app.
    result = mv_app.
  ENDMETHOD.

  METHOD get_app_instance.

    IF mo_tab IS BOUND.
      result = mo_tab->get_app( ).
    ENDIF.

  ENDMETHOD.

  METHOD get_nav_called.
    result = mo_nav_called.
  ENDMETHOD.

  METHOD get_nav_left.
    result = mo_nav_left.
  ENDMETHOD.

  METHOD get_timer.
    result = ms_timer.
  ENDMETHOD.

  METHOD nav_detect.
    DATA ls_before LIKE key_before.
    DATA lv_index TYPE i.
      DATA ls_entry TYPE /z2ui5/cl_frontend_sim=>ty_s_app_key.
            DATA temp107 TYPE REF TO lcl_caller.

    CLEAR: mo_nav_called,
           mo_nav_left.

    " no teardown of the standalone layers - no hop
    IF mv_views_hop = abap_false.
      RETURN.
    ENDIF.

    " another app answers: another class or another instance - or, when the
    " app before is known by its class only (a resume without state),
    " another class
    ls_before = key_before.
    IF ls_before IS INITIAL.
      IF app_before IS INITIAL OR app_before = mv_app.
        RETURN.
      ENDIF.
      CLEAR ls_before.
      ls_before-name = app_before.
    ELSEIF ls_before = ms_app_key.
      RETURN.
    ENDIF.

    " a navigation ends the timer of the app left - the response of the app
    " reached arms its own (timer_set( ) declares one, a STOP_TIMER says so)
    CLEAR ms_timer.

    " back: the app reached called on the way here. An entry without id is
    " an app that was no navigation target before - the leave to it gives
    " it one
    lv_index = lines( mt_nav_stack ).
    WHILE lv_index > 0.
      READ TABLE mt_nav_stack INTO ls_entry INDEX lv_index.
      IF ls_entry-name = ms_app_key-name AND ( ls_entry-id IS INITIAL OR ls_entry-id = ms_app_key-id ).
        DELETE mt_nav_stack FROM lv_index TO lines( mt_nav_stack ).
        " the simulator's caller of start_called( ) read the instance that
        " left with get_app_prev( ) - any other caller is not asked
        TRY.
            temp107 ?= mo_app_last.
            mo_nav_left = temp107->mo_left.
          CATCH cx_sy_move_cast_error ##NO_HANDLER.
        ENDTRY.
        IF mo_nav_left IS NOT BOUND.
          mo_nav_left = prev.
        ENDIF.
        RETURN.
      ENDIF.
      lv_index = lv_index - 1.
    ENDWHILE.

    " forward: the app before is the caller now
    INSERT ls_before INTO TABLE mt_nav_stack.
    mo_nav_called = mo_app_last.

  ENDMETHOD.

  METHOD timer_read.
    DATA ls_action LIKE LINE OF mt_action.
          DATA lv_delay TYPE string.
          DATA lv_flag TYPE string.
          DATA temp58 TYPE xsdboolean.
          DATA temp59 TYPE xsdboolean.

    " one timer per tab (ViewOps evStartTimer): a START_TIMER arms it - its
    " fourth argument X repeats it - STOP_TIMER ends it, and a one-shot
    " timer is spent by every roundtrip that does not arm it again
    IF ms_timer-repeat = abap_false.
      CLEAR ms_timer.
    ENDIF.

    LOOP AT mt_action INTO ls_action.
      CASE ls_action-name.
        WHEN /z2ui5/if_client=>cs_event-start_timer.
          CLEAR ms_timer.
          READ TABLE ls_action-t_arg INTO ms_timer-event INDEX 1.
          READ TABLE ls_action-t_arg INTO lv_delay INDEX 2.
          IF sy-subrc = 0 AND lv_delay CO `0123456789` AND lv_delay IS NOT INITIAL.
            ms_timer-delay_ms = lv_delay.
          ENDIF.
          READ TABLE ls_action-t_arg INTO lv_flag INDEX 3.
          temp58 = boolc( sy-subrc = 0 AND ( lv_flag = abap_true OR lv_flag = `true` ) ).
          ms_timer-no_busy = temp58.
          READ TABLE ls_action-t_arg INTO lv_flag INDEX 4.
          temp59 = boolc( sy-subrc = 0 AND ( lv_flag = abap_true OR lv_flag = `true` ) ).
          ms_timer-repeat  = temp59.
          CLEAR: lv_delay,
                 lv_flag.
        WHEN /z2ui5/if_client=>cs_event-stop_timer.
          CLEAR ms_timer.
      ENDCASE.
    ENDLOOP.

  ENDMETHOD.

  METHOD app_key.

    IF app IS NOT BOUND.
      RETURN.
    ENDIF.
    " the class name the framework writes into S_FRONT.APP
    result-name = substring_after( val = cl_abap_classdescr=>get_class_name( app )
                                   sub = `\CLASS=` ).
    result-id   = app->id_app.

  ENDMETHOD.

  METHOD get_id.
    result = mv_id.
  ENDMETHOD.

  METHOD is_sticky.
    DATA temp60 TYPE xsdboolean.
    temp60 = boolc( mo_tab IS BOUND AND mo_tab->check_sticky( ) = abap_true ).
    result = temp60.
  ENDMETHOD.

  METHOD get_state.

    DATA temp108 TYPE ty_s_state.
    DATA ls_state LIKE temp108.
        DATA temp109 TYPE REF TO /z2ui5/if_ui5_ajs.
        DATA lo_json LIKE temp109.
        DATA lx TYPE REF TO cx_root.
    CLEAR temp108.
    temp108-version = 1.
    temp108-id = mv_id.
    temp108-app = mv_app.
    temp108-routing = ms_nav-routing.
    temp108-model_last = mv_model_last.
    temp108-t_layer = mt_layer.
    temp108-timer = ms_timer.
    temp108-app_key = ms_app_key.
    temp108-t_nav_stack = mt_nav_stack.
    ls_state = temp108.
    TRY.
        temp109 ?= /z2ui5/cl_ui5_ajs=>create_empty( ).
        lo_json = temp109.
        lo_json->set( iv_path = `/`
                      iv_val  = ls_state ).
        result = lo_json->stringify( ).
      CATCH cx_root INTO lx.
        RAISE EXCEPTION TYPE /z2ui5/cx_ui5_util_error EXPORTING val = lx.
    ENDTRY.

  ENDMETHOD.

  METHOD get_roundtrip.
    result = mv_roundtrip.
  ENDMETHOD.

  METHOD get_response_json.
    result = mv_resp_json.
  ENDMETHOD.

  METHOD get_request_json.
    result = mv_req_json.
  ENDMETHOD.

  METHOD conv_name_to_path.

    result = to_upper( condense( name ) ).
    IF result IS INITIAL OR result(1) <> `/`.
      result = |/{ result }|.
    ENDIF.

  ENDMETHOD.

ENDCLASS.
