#pragma once
#include <pugixml.hpp>
#include <stdexcept>

// The stock downloader's return record omits the provider's signature and
// other active loans. Keep the entire signed element, separate from that file.
inline bool exportLoan(const pugi::xml_document& reply, pugi::xml_document& output)
{
    auto token = reply.select_node("/envelope/loanToken").node();
    auto result = reply.select_node("/envelope/fulfillmentResult").node();
    auto license = result.select_node("resourceItemInfo/licenseToken").node();
    if (!token) {
        if (result.child("returnable").text().as_bool() || license.select_node("permissions//loan"))
            throw std::runtime_error("The lending service did not supply a signed loan token.");
        return false;
    }
    auto data = output.append_child("loanData");
    data.append_attribute("xmlns") = "http://ns.adobe.com/adept";
    data.append_copy(license.child("licenseURL"));
    data.append_copy(token);
    return true;
}
