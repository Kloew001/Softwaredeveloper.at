using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;

namespace SoftwaredeveloperDotAt.Infrastructure.Core.EntityFramework;

public static class EntityCreationExtensions
{
    public static async Task<TEntity> GetOrCreateEntityAsync<TEntity>(
        this IDbContext context,
        IServiceProvider serviceProvider,
        string lockId,
        Func<IDbContext, CancellationToken, Task<TEntity?>> findEntityAsync,
        Func<TEntity> createEntity,
        CancellationToken cancellationToken = default)
        where TEntity : Entity
    {
        var entity = await findEntityAsync(context, cancellationToken);

        if (entity != null)
            return entity;

        var entityId = await EnsureEntityAsync(serviceProvider, lockId, findEntityAsync, createEntity, cancellationToken);

        return await context.Set<TEntity>()
            .SingleAsync(_ => _.Id == entityId, cancellationToken);
    }

    public static async Task<Guid> EnsureEntityAsync<TEntity>(
        IServiceProvider serviceProvider,
        string lockId,
        Func<IDbContext, CancellationToken, Task<TEntity?>> findEntityAsync,
        Func<TEntity> createEntity,
        CancellationToken cancellationToken = default)
        where TEntity : Entity
    {
        await using var scope = serviceProvider.CreateAsyncScope();
        var scopeContext = scope.ServiceProvider.GetRequiredService<IDbContext>();

        await using var distributedLock = scope.ServiceProvider.GetRequiredService<IDistributedLockService>();

        var lockAcquired = await distributedLock.TryAcquireLockAsync(lockId, cancellationToken: cancellationToken);

        if (!lockAcquired)
            throw new InvalidOperationException($"Lock could not be acquired for EnsureEntity '{lockId}'.");

        var entity = await findEntityAsync(scopeContext, cancellationToken);

        if (entity != null)
            return entity.Id;

        entity = createEntity();

        scopeContext.Add(entity);

        try
        {
            await scopeContext.SaveChangesAsync(cancellationToken);
            return entity.Id;
        }
        catch (DbUpdateException)
        {
            scopeContext.Entry(entity).State = EntityState.Detached;

            var existingEntity = await findEntityAsync(scopeContext, cancellationToken);
            if (existingEntity != null)
                return existingEntity.Id;

            throw;
        }
    }
}
