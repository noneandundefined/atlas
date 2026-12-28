#include "integrations/office.h"
#include "integrations/access.h"
#include "providers/local.h"

#include <openssl/evp.h>
#include <stdlib.h>
#include <string.h>

static const char* stages[] = {"idea", "planned", "doing", "done", NULL};

static const char* origin(const char* name)
{
    static const struct
    {
        const char* name;
        const char* url;
    } services[] = {
        {"github", "https://api.github.com"},
        {"notion", "https://api.notion.com"},
        {"trello", "https://api.trello.com"},
        {"calendar", "https://www.googleapis.com/calendar/v3"},
        {"sheets", "https://sheets.googleapis.com"},
        {"drive", "https://www.googleapis.com/drive/v3"},
        {"figma", "https://api.figma.com"},
    };

    for (size_t i = 0; i < sizeof(services) / sizeof(*services); i++)
    {
        if (!strcmp(name, services[i].name))
        {
            return services[i].url;
        }
    }

    return NULL;
}

static bool identifier(const char* text)
{
    const char* valid = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    return text && *text && strlen(text) <= 200 && strspn(text, valid) == strlen(text);
}

static const char* stage_code(json_t* config, const char* value)
{
    for (int i = 0; *value && stages[i]; i++)
    {
        if (!strcmp(json_text(config, stages[i]), value))
        {
            return stages[i];
        }
    }
    return NULL;
}

static bool writable(const struct office_client* client, const char* service)
{
    if (!client->writes || !client->direct)
    {
        return client->writes;
    }

    const char* flag = NULL;
    if (!strcmp(service, "calendar"))
    {
        flag = getenv("ATLAS_CALENDAR_WRITES");
    }
    else if (!strcmp(service, "notion") || !strcmp(service, "github") || !strcmp(service, "trello"))
    {
        flag = getenv("ATLAS_BOARD_WRITES");
    }
    return flag && !strcmp(flag, "true");
}

// Consume path and body, including on an authorization failure.
static json_t* exchange(struct office_client* client, const char* service, const char* method,
                        json_t* path, json_t* body, bool write)
{
    const char* base = origin(service);
    bool get = !strcmp(method, "GET");
    bool allowed = base && path && (get || body) && (!write || writable(client, service)) &&
                   json_is_object(json_object_get(client->settings, service)) && client->allowed(client->context, service, write);
    char* header = allowed && client->direct ? access_header("office", service, base) : NULL;
    json_t* url = NULL;
    if (allowed && (!client->direct || header))
    {
        url = client->direct ? json_sprintf("%s%s", base, json_string_value(path)) : json_sprintf("http://emulator:8090/office/%s%s", service, json_string_value(path));
    }

    json_t* result = NULL;
    if (url)
    {
        struct http_request request = {
            .url = json_string_value(url),
            .get = get,
            .method = method,
            .body = body,
            .authorization = header,
            .public_https = client->direct,
            .extra_header = !strcmp(service, "notion") ? "Notion-Version: 2025-09-03" : "User-Agent: Atlas",
            .progress = client->running,
            .context = client->context,
        };
        struct http_response response = http_post(&request);
        if (response.status >= 200 && response.status < 300 && !json_object_get(response.body, "errors") &&
            !json_object_get(response.body, "error"))
        {
            result = response.body;
        }
        else
        {
            json_decref(response.body);
        }
    }

    access_release(header);
    json_decref(url);
    json_decref(path);
    json_decref(body);
    return result;
}

static bool board_configured(json_t* config, const char* service)
{
    if (!strcmp(service, "calendar"))
    {
        return json_object_size(config) == 1 && identifier(json_text(config, "calendar"));
    }

    for (int i = 0; stages[i]; i++)
    {
        const char* value = json_text(config, stages[i]);
        if (!*value || strcmp(stage_code(config, value), stages[i]))
        {
            return false;
        }
    }

    if (!strcmp(service, "github"))
    {
        const char* repo = json_text(config, "repo");
        const char* slash = strchr(repo, '/');
        const char* allowed = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._/";
        return json_object_size(config) == 7 && identifier(json_text(config, "project")) &&
               identifier(json_text(config, "field")) && slash && slash > repo && slash[1] &&
               !strchr(slash + 1, '/') && !strstr(repo, "..") && strspn(repo, allowed) == strlen(repo);
    }

    if (!strcmp(service, "notion"))
    {
        return json_object_size(config) == 5 && identifier(json_text(config, "source"));
    }
    return !strcmp(service, "trello") && json_object_size(config) == 4;
}

static json_t* target(struct office_client* client, const char* service)
{
    json_t* config = json_object_get(client->settings, service);
    char* encoded = board_configured(config, service) ? json_dumps(config, JSON_COMPACT | JSON_SORT_KEYS) : NULL;
    json_t* value = encoded ? json_sprintf("%s/%s/%s", client->direct ? "direct" : "fixture", service, encoded) : NULL;
    free(encoded);
    return value;
}

json_t* office_targets(struct office_client* client)
{
    json_t* result = json_object();
    const char* names[] = {"github", "notion", "trello", "calendar", NULL};
    for (int i = 0; result && client->writes && names[i]; i++)
    {
        if (!writable(client, names[i]))
        {
            continue;
        }

        json_t* value = target(client, names[i]);
        char* header = client->direct ? access_header("office", names[i], origin(names[i])) : NULL;
        if (value && (!client->direct || header) && json_object_set(result, names[i], value))
        {
            json_decref(result);
            result = NULL;
        }
        access_release(header);
        json_decref(value);
    }
    return result;
}

static json_t* saved(json_t* item, const char* id, const char* url, const char* stage)
{
    const char* service = json_text(item, "service");
    const char* prefix = "https://github.com/";
    if (!strcmp(service, "notion"))
    {
        prefix = "https://www.notion.so/";
    }
    else if (!strcmp(service, "trello"))
    {
        prefix = "https://trello.com/c/";
    }
    else if (!strcmp(service, "calendar"))
    {
        prefix = url && !strncmp(url, "https://calendar.google.com/", 28) ? "https://calendar.google.com/calendar/event?eid=" : "https://www.google.com/calendar/event?eid=";
    }

    if (!identifier(id) || !stage || !url || strncmp(url, prefix, strlen(prefix)) ||
        strlen(url) > 700 || strpbrk(url, " \n\r\t#") || (strcmp(service, "calendar") && strchr(url, '?')))
    {
        return NULL;
    }
    return json_pack("{s:s,s:O,s:s,s:s,s:s,s:s}", "op", "save", "id", json_object_get(item, "job_id"),
                     "remote_id", id, "link", url, "stage", stage, "target", json_text(item, "target"));
}

static const char* field(json_t* item, size_t i)
{
    const char* value = json_string_value(json_array_get(json_object_get(item, "fields"), i));
    return value ? value : "";
}

static json_t* graphql(struct office_client* client, const char* query, json_t* variables, bool write)
{
    if (!variables)
    {
        return NULL;
    }
    json_t* response = exchange(client, "github", "POST", json_string("/graphql"),
                                json_pack("{s:s,s:o}", "query", query, "variables", variables), write);
    json_t* data = json_incref(json_object_get(response, "data"));
    json_decref(response);
    return data;
}

static json_t* github_stage(struct office_client* client, json_t* item, const char* id, const char* link, const char* move)
{
    json_t* cfg = json_object_get(client->settings, "github");
    if (move)
    {
        const char* mutation = "mutation($project:ID!,$item:ID!,$field:ID!,$option:String!){"
                               "updateProjectV2ItemFieldValue(input:{projectId:$project,itemId:$item,fieldId:$field,"
                               "value:{singleSelectOptionId:$option}}){projectV2Item{id}}}";
        json_t* data = graphql(client, mutation, json_pack("{s:s,s:s,s:s,s:s}", "project", json_text(cfg, "project"), "item", id, "field", json_text(cfg, "field"), "option", json_text(cfg, move)), true);
        json_t* update = json_object_get(data, "updateProjectV2ItemFieldValue");
        bool ok = !strcmp(json_text(json_object_get(update, "projectV2Item"), "id"), id);
        json_decref(data);
        if (!ok)
        {
            return NULL;
        }
    }

    const char* query = "query($item:ID!){node(id:$item){... on ProjectV2Item{"
                        "fieldValueByName(name:\"Status\"){... on ProjectV2ItemFieldSingleSelectValue{optionId}}}}}";
    json_t* data = graphql(client, query, json_pack("{s:s}", "item", id), false);
    json_t* status = json_object_get(json_object_get(data, "node"), "fieldValueByName");
    bool unset = json_is_null(status);
    const char* stage = stage_code(cfg, json_text(status, "optionId"));
    json_t* result = saved(item, id, link, stage);
    json_decref(data);
    if (!move && unset && !*json_text(item, "remote_id"))
    {
        return github_stage(client, item, id, link, "idea");
    }
    return result;
}

static json_t* github_issue(struct office_client* client, json_t* item, json_t* description)
{
    json_t* cfg = json_object_get(client->settings, "github");
    const char* repo = json_text(cfg, "repo");
    if (*json_text(item, "remote_id"))
    {
        return github_stage(client, item, json_text(item, "remote_id"), json_text(item, "link"), NULL);
    }

    json_t* response = NULL;
    json_t* issue = NULL;
    if (description)
    {
        response = exchange(client, "github", "POST", json_sprintf("/repos/%s/issues", repo),
                            json_pack("{s:s,s:O}", "title", field(item, 1), "body", description), true);
        issue = response;
    }
    else
    {
        // Only a matching marker can resume attachment after a lost create response.
        response = exchange(client, "github", "GET", json_sprintf("/repos/%s/issues?state=all&per_page=100", repo), NULL, false);
        json_t* marker = json_sprintf("<!-- atlas:%" JSON_INTEGER_FORMAT " -->", json_integer_value(json_object_get(item, "job_id")));
        size_t i;
        json_t* candidate;
        json_array_foreach(response, i, candidate)
        {
            if (marker && !json_object_get(candidate, "pull_request") &&
                !strcmp(json_text(candidate, "title"), field(item, 1)) &&
                strstr(json_text(candidate, "body"), json_string_value(marker)))
            {
                if (issue)
                {
                    issue = NULL;
                    break;
                }
                issue = candidate;
            }
        }
        json_decref(marker);
    }

    json_t* result = NULL;
    const char* node = json_text(issue, "node_id");
    if (identifier(node))
    {
        const char* mutation = "mutation($project:ID!,$issue:ID!){"
                               "addProjectV2ItemById(input:{projectId:$project,contentId:$issue}){item{id}}}";
        json_t* data = graphql(client, mutation, json_pack("{s:s,s:s}", "project", json_text(cfg, "project"), "issue", node), true);
        const char* id = json_text(json_object_get(json_object_get(data, "addProjectV2ItemById"), "item"), "id");
        if (identifier(id))
        {
            const char* link = json_text(issue, "html_url");
            result = github_stage(client, item, id, link, description ? "idea" : NULL);
        }
        json_decref(data);
    }
    json_decref(response);
    return result;
}

static json_t* alternate(struct office_client* client, json_t* item, json_t* description, const char* move)
{
    const char* service = json_text(item, "service");
    json_t* cfg = json_object_get(client->settings, service);
    bool notion = !strcmp(service, "notion");
    const char* id = json_text(item, "remote_id");
    const char* path = notion ? "/v1/pages" : "/1/cards";
    const char* method = "GET";
    json_t* body = NULL;
    if (description)
    {
        method = "POST";
        if (notion)
        {
            body = json_pack("{s:{s:s,s:s},s:{s:{s:[{s:{s:s}}]},s:{s:[{s:{s:O}}]},s:{s:{s:s}}}}",
                             "parent", "type", "data_source_id", "data_source_id", json_text(cfg, "source"),
                             "properties", "Name", "title", "text", "content", field(item, 1),
                             "Description", "rich_text", "text", "content", description, "Status", "status", "name", json_text(cfg, "idea"));
        }
        else
        {
            body = json_pack("{s:s,s:s,s:O}", "idList", json_text(cfg, "idea"), "name", field(item, 1),
                             "desc", description);
            if (*field(item, 5) && json_object_set_new(body, "due", json_string(field(item, 5))))
            {
                json_decref(body);
                return NULL;
            }
        }
    }
    else if (!identifier(id))
    {
        return NULL;
    }
    else if (move)
    {
        method = notion ? "PATCH" : "PUT";
        body = notion ? json_pack("{s:{s:{s:{s:s}}}}", "properties", "Status", "status", "name", json_text(cfg, move)) : json_pack("{s:s}", "idList", json_text(cfg, move));
    }

    json_t* url = description ? json_string(path) : json_sprintf("%s/%s", path, id);
    json_t* data = exchange(client, service, method, url, body, description || move);
    json_t* status = json_object_get(json_object_get(json_object_get(data, "properties"), "Status"), "status");
    const char* value = notion ? json_text(status, "name") : json_text(data, "idList");
    json_t* result = saved(item, json_text(data, "id"), json_text(data, "url"), stage_code(cfg, value));
    json_decref(data);
    return result;
}

static json_t* calendar(struct office_client* client, json_t* item, bool create)
{
    const char* name = json_text(json_object_get(client->settings, "calendar"), "calendar");
    json_t* key = json_sprintf("atlas%" JSON_INTEGER_FORMAT, json_integer_value(json_object_get(item, "job_id")));
    if (!key || !identifier(name))
    {
        json_decref(key);
        return NULL;
    }
    json_t* body = create ? json_pack("{s:O,s:s,s:{s:s},s:{s:s}}", "id", key, "summary", field(item, 1),
                                      "start", "dateTime", field(item, 2), "end", "dateTime", field(item, 3))
                          : NULL;
    json_t* path = create ? json_sprintf("/calendars/%s/events", name) : json_sprintf("/calendars/%s/events/%s", name, json_string_value(key));
    json_t* data = exchange(client, "calendar", create ? "POST" : "GET", path, body, create);
    json_t* result = NULL;
    if (!strcmp(json_text(data, "id"), json_string_value(key)))
    {
        result = saved(item, json_text(data, "id"), json_text(data, "htmlLink"), "event");
    }
    json_decref(data);
    json_decref(key);
    return result;
}

json_t* office_item(struct office_client* client, json_t* item, bool create, const char* move)
{
    const char* service = json_text(item, "service");
    json_t* destination = target(client, service);
    bool valid = destination && json_equal(destination, json_object_get(item, "target"));
    json_decref(destination);
    if (!valid)
    {
        return NULL;
    }

    if (!strcmp(service, "calendar"))
    {
        return calendar(client, item, create);
    }

    json_t* description = NULL;
    if (create)
    {
        description = json_sprintf("%s\n\nКритерии готовности — %s\nПриоритет — %s\nСрок — %s\n<!-- atlas:%" JSON_INTEGER_FORMAT " -->",
                                   field(item, 2), field(item, 3), field(item, 4), *field(item, 5) ? field(item, 5) : "не задан",
                                   json_integer_value(json_object_get(item, "job_id")));
        if (!description)
        {
            return NULL;
        }
    }

    json_t* result = NULL;
    if (!strcmp(service, "github"))
    {
        result = move ? github_stage(client, item, json_text(item, "remote_id"), json_text(item, "link"), move) : github_issue(client, item, description);
    }
    else
    {
        result = alternate(client, item, description, move);
    }
    json_decref(description);
    return result;
}

static json_t* preview(struct office_client* client, const char* url)
{
    if ((client->direct && strncmp(url, "https://", 8)) ||
        (!client->direct && strcmp(url, "http://emulator:8090/office/thumb")) ||
        !client->allowed(client->context, "figma", false))
    {
        return NULL;
    }

    // Never forward the file credential to the thumbnail host.
    struct http_request request = {.get = true, .url = url, .public_https = client->direct, .download_limit = 2 << 20, .progress = client->running, .context = client->context};
    struct http_response response = http_post(&request);
    json_t* result = NULL;
    if (response.status == 200 && response.download_size > 0)
    {
        size_t length = 4 * ((response.download_size + 2) / 3);
        unsigned char* encoded = malloc(length + 1);
        if (encoded && EVP_EncodeBlock(encoded, response.download, (int)response.download_size) == (int)length)
        {
            result = json_stringn((const char*)encoded, length);
        }
        free(encoded);
    }
    free(response.download);
    json_decref(response.body);
    return result;
}

json_t* office_read(struct office_client* client, const char* service, const char* value)
{
    json_t* path = NULL;
    bool sheets = !strcmp(service, "sheets");
    bool drive = !strcmp(service, "drive");
    if (sheets)
    {
        const char* id = json_text(json_object_get(client->settings, service), "sheet");
        if (identifier(id))
        {
            path = json_sprintf("/v4/spreadsheets/%s/values/%s", id, value);
        }
    }
    else if (drive)
    {
        path = json_sprintf("/files/%s?fields=id,name,webViewLink", value);
    }
    else if (!strcmp(service, "figma"))
    {
        path = json_sprintf("/v1/files/%s?depth=1", value);
    }

    json_t* data = exchange(client, service, "GET", path, NULL, false);
    const char* name = json_text(data, "name");
    json_t* result = NULL;
    const char* demo = client->direct ? "" : "Демо · ";
    if (sheets && json_is_array(json_object_get(data, "values")))
    {
        char* values = json_dumps(json_object_get(data, "values"), JSON_COMPACT);
        if (values && strlen(values) <= 3000)
        {
            result = json_pack("{s:o}", "text", json_sprintf("%sSheets · %s\n%s", demo, value, values));
        }
        free(values);
    }
    else if (drive && *name && strlen(name) < 500 && !strcmp(json_text(data, "id"), value))
    {
        result = json_pack("{s:o}", "text", json_sprintf("%sDrive · %s\nhttps://drive.google.com/open?id=%s", demo, name, value));
    }
    else if (!drive && !sheets && *name && strlen(name) < 500)
    {
        result = json_pack("{s:o}", "text", json_sprintf("%sFigma · %s\nhttps://www.figma.com/design/%s", demo, name, value));
        json_t* image = preview(client, json_text(data, "thumbnailUrl"));
        if (image)
        {
            json_object_set_new(result, "preview", image);
        }
    }
    json_decref(data);
    return result;
}
