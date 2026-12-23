#include "loan_export.h"
#include <cassert>

int main() {
    pugi::xml_document reply, output;
    assert(reply.load_string(R"(<envelope xmlns="http://ns.adobe.com/adept">
        <fulfillmentResult><fulfillment>id-1</fulfillment><resourceItemInfo><licenseToken><licenseURL>service</licenseURL>
        <permissions><display><loan>one</loan><until>2026-12-24T10:00:00Z</until></display></permissions></licenseToken></resourceItemInfo></fulfillmentResult>
        <loanToken><user>reader</user><operatorURL>provider</operatorURL>
        <loan>one</loan><loan>two</loan><signature>signed</signature></loanToken>
        <other>unrelated</other></envelope>)"));
    assert(exportLoan(reply, output));
    assert(output.select_nodes("/loanData/loanToken/loan").size() == 2);
    assert(output.select_node("/loanData/loanToken/signature[text()='signed']"));
    assert(output.select_node("/loanData/licenseURL[text()='service']"));
    assert(output.select_node("/loanData/fulfillment[text()='id-1']"));
    assert(output.select_node("/loanData/until[text()='2026-12-24T10:00:00Z']"));
    assert(!output.select_node("//other"));
    assert(!output.select_node("//licenseToken"));

    reply.child("envelope").remove_child("loanToken");
    output.reset();
    bool refused = false;
    try { exportLoan(reply, output); } catch (const std::runtime_error&) { refused = true; }
    assert(refused);
    reply.load_string("<envelope><fulfillmentResult><returnable>false</returnable></fulfillmentResult></envelope>");
    assert(!exportLoan(reply, output));
    assert(!output.document_element());
}
