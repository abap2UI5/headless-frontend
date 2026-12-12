" The caller z2ui5_cl_frontend_sim=>start_called( ) puts in front of the app
" under test: it calls that app in its first main( ) and does nothing else,
" so the app runs as the target of a nav_app_call( ) - the way a popup app,
" a value help or a confirmation is reached - and its nav_app_leave( ) has
" somewhere to go back to. Back here it keeps the instance that left
" (get_app_prev( )), which get_nav_left( ) of the simulator answers.
CLASS lcl_caller DEFINITION FINAL.

  PUBLIC SECTION.
    INTERFACES /z2ui5/if_app.

    " the instance that left back to this caller, with its result
    DATA mo_left TYPE REF TO /z2ui5/if_app.

    " OPTIONAL: a draft restore creates the instance without arguments
    METHODS constructor
      IMPORTING
        app TYPE REF TO /z2ui5/if_app OPTIONAL.

  PROTECTED SECTION.
  PRIVATE SECTION.
    DATA mo_app TYPE REF TO /z2ui5/if_app.
ENDCLASS.


CLASS lcl_caller IMPLEMENTATION.

  METHOD constructor.

    mo_app = app.

  ENDMETHOD.

  METHOD /z2ui5/if_app~main.

    IF client->check_on_init( ) = abap_true.
      client->nav_app_call( mo_app ).
      " the called app is saved in a draft of its own - this one need not
      " carry it
      CLEAR mo_app.
    ELSEIF client->check_on_nav_back( ) = abap_true.
      mo_left = client->get_app_prev( ).
    ENDIF.

  ENDMETHOD.

ENDCLASS.
