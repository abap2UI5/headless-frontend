CLASS ltcl_view_check DEFINITION FINAL
  FOR TESTING RISK LEVEL HARMLESS DURATION SHORT.

  PRIVATE SECTION.
    CONSTANTS c_open TYPE string VALUE `<mvc:View xmlns="sap.m" xmlns:mvc="sap.ui.core.mvc" xmlns:core="sap.ui.core">`.
    CONSTANTS c_close TYPE string VALUE `</mvc:View>`.

    "! the lines of result that start with the rule
    METHODS count_rule
      IMPORTING
        t_line        TYPE string_table
        rule          TYPE string
      RETURNING
        VALUE(result) TYPE i.

    METHODS test_clean_view       FOR TESTING RAISING cx_static_check.
    METHODS test_not_well_formed  FOR TESTING RAISING cx_static_check.
    METHODS test_enum_empty       FOR TESTING RAISING cx_static_check.
    METHODS test_raw_javascript   FOR TESTING RAISING cx_static_check.
    METHODS test_event_arguments  FOR TESTING RAISING cx_static_check.
    METHODS test_row_template     FOR TESTING RAISING cx_static_check.
    METHODS test_parse_xml        FOR TESTING RAISING cx_static_check.
    METHODS test_check_actions    FOR TESTING RAISING cx_static_check.

ENDCLASS.


CLASS ltcl_view_check IMPLEMENTATION.

  METHOD count_rule.

    LOOP AT t_line INTO DATA(lv_line).
      IF lv_line CP |{ rule } *|.
        result = result + 1.
      ENDIF.
    ENDLOOP.

  ENDMETHOD.

  METHOD test_clean_view.

    " what the framework writes keeps every rule: an enum as a literal and
    " as an expression with fallback, a wire with simple arguments, a
    " frontend action, a display-only CheckBox in a row
    DATA(lv_xml) = c_open
        && `<Button text="Go" type="Emphasized" press=".eB(['GO'], 'x', ${/NAME}, 12, ${$parameters>/selectedItem/key})"/>`
        && `<ObjectStatus text="s" state="{= ${/STATE} || 'None' }"/>`
        && `<Button text="Close" press=".eF('POPUP_CLOSE')"/>`
        && `<Switch state="{/ON}"/>`
        && `<Table items="{/MT_ROW}"><items><ColumnListItem><cells><CheckBox selected="{DONE}" displayOnly="true"/>`
        && `<Link text="{NAME}" href="{URL}"/></cells></ColumnListItem></items></Table>`
        && c_close.

    DATA(lt_found) = /z2ui5/cl_frontend_view=>check_xml( lv_xml ).
    cl_abap_unit_assert=>assert_initial( act = lt_found
                                         msg = concat_lines_of( table = lt_found
                                                                sep   = ` | ` ) ).

  ENDMETHOD.

  METHOD test_not_well_formed.

    DATA(lt_found) = /z2ui5/cl_frontend_view=>check_xml( c_open && `<Button text="x">` && c_close ).

    cl_abap_unit_assert=>assert_equals( exp = 1
                                        act = lines( lt_found ) ).
    cl_abap_unit_assert=>assert_equals( exp = 1
                                        act = count_rule( t_line = lt_found
                                                          rule   = `V1` ) ).

  ENDMETHOD.

  METHOD test_enum_empty.

    " empty, a plain binding, an expression without a fallback - three; the
    " boolean state of a Switch is no enum
    DATA(lv_xml) = c_open
        && `<ObjectStatus state=""/>`
        && `<ObjectStatus state="{/STATE}"/>`
        && `<ObjectStatus state="{= ${/STATE} }"/>`
        && `<Button type="{= ${/OK} ? 'Accept' : 'Reject' }"/>`
        && `<Switch state="{/ON}"/>`
        && c_close.

    DATA(lt_found) = /z2ui5/cl_frontend_view=>check_xml( lv_xml ).
    cl_abap_unit_assert=>assert_equals( exp = 3
                                        act = count_rule( t_line = lt_found
                                                          rule   = `V2` )
                                        msg = concat_lines_of( table = lt_found
                                                               sep   = ` | ` ) ).

  ENDMETHOD.

  METHOD test_raw_javascript.

    " a handler that is code, a wire behind code, an action without a name
    " and a script element - four
    DATA(lv_xml) = c_open
        && `<Button press="alert(1)"/>`
        && `<Button press=".eB(['GO']); window.close()"/>`
        && `<Button press=".eF(POPUP_CLOSE)"/>`
        && `<core:HTML content="&lt;script&gt;alert(1)&lt;/script&gt;"/>`
        && c_close.

    DATA(lt_found) = /z2ui5/cl_frontend_view=>check_xml( lv_xml ).
    cl_abap_unit_assert=>assert_equals( exp = 4
                                        act = count_rule( t_line = lt_found
                                                          rule   = `V10` )
                                        msg = concat_lines_of( table = lt_found
                                                               sep   = ` | ` ) ).

  ENDMETHOD.

  METHOD test_event_arguments.

    " an expression and a $event without a path are not simple, a comma
    " inside a quoted literal is no separator, an event without a name
    DATA(lv_xml) = c_open
        && `<Button press=".eB(['GO'], ${/A} + 1, 'a,b')"/>`
        && `<Button press=".eB(['GO'], ${$event})"/>`
        && `<Button press=".eB([], 'x')"/>`
        && c_close.

    DATA(lt_found) = /z2ui5/cl_frontend_view=>check_xml( lv_xml ).
    cl_abap_unit_assert=>assert_equals( exp = 3
                                        act = count_rule( t_line = lt_found
                                                          rule   = `V3` )
                                        msg = concat_lines_of( table = lt_found
                                                               sep   = ` | ` ) ).

  ENDMETHOD.

  METHOD test_row_template.

    " an Input in the row of a sap.m.Table and a press in a sap.ui.table
    " template - two; an app with editable rows switches the rule off
    DATA(lv_xml) = `<mvc:View xmlns="sap.m" xmlns:mvc="sap.ui.core.mvc" xmlns:table="sap.ui.table">`
        && `<Table items="{/MT_ROW}"><items><ColumnListItem><cells><Input value="{NAME}"/></cells></ColumnListItem></items></Table>`
        && `<table:Table rows="{/MT_ROW}"><table:columns><table:Column><table:template>`
        && `<Text text="{NAME}" press=".eB(['ROW'])"/>`
        && `</table:template></table:Column></table:columns></table:Table>`
        && c_close.

    DATA(lt_found) = /z2ui5/cl_frontend_view=>check_xml( lv_xml ).
    cl_abap_unit_assert=>assert_equals( exp = 2
                                        act = count_rule( t_line = lt_found
                                                          rule   = `V11` )
                                        msg = concat_lines_of( table = lt_found
                                                               sep   = ` | ` ) ).
    cl_abap_unit_assert=>assert_initial( /z2ui5/cl_frontend_view=>check_xml( xml         = lv_xml
                                                                       check_items = abap_false ) ).

  ENDMETHOD.

  METHOD test_parse_xml.

    DATA(lt_node) = /z2ui5/cl_frontend_view=>parse_xml(
        `<mvc:View xmlns="sap.m" xmlns:mvc="sap.ui.core.mvc"><Button id="btnGo" text="Go"/></mvc:View>` ).

    cl_abap_unit_assert=>assert_equals( exp = 2
                                        act = lines( lt_node ) ).
    cl_abap_unit_assert=>assert_equals( exp = `View`
                                        act = lt_node[ 1 ]-name ).
    cl_abap_unit_assert=>assert_equals( exp = `mvc`
                                        act = lt_node[ 1 ]-prefix ).
    cl_abap_unit_assert=>assert_equals( exp = `btnGo`
                                        act = lt_node[ 2 ]-id ).
    cl_abap_unit_assert=>assert_equals( exp = 1
                                        act = lt_node[ 2 ]-parent ).
    cl_abap_unit_assert=>assert_equals( exp = 2
                                        act = lines( lt_node[ 2 ]-t_attr ) ).

  ENDMETHOD.

  METHOD test_check_actions.

    DATA(lt_found) = /z2ui5/cl_frontend_view=>check_actions(
        VALUE #( ( /z2ui5/if_client=>cs_event-start_timer )
                 ( `MESSAGE_TOAST` )
                 ( /z2ui5/if_client=>cs_event-start_timer ) ) ).

    cl_abap_unit_assert=>assert_equals( exp = 1
                                        act = count_rule( t_line = lt_found
                                                          rule   = `V4` ) ).
    cl_abap_unit_assert=>assert_initial( /z2ui5/cl_frontend_view=>check_actions(
        VALUE #( ( /z2ui5/if_client=>cs_event-start_timer ) ) ) ).

  ENDMETHOD.

ENDCLASS.
